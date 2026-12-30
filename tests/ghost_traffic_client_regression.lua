-- SPDX-License-Identifier: GPL-3.0-only
package.path = "BeamJoyClient/lua/?.lua;" .. package.path
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local sim = require("ge/extensions/beamjoy/ghostTrafficSim")
local render = require("ge/extensions/beamjoy/ghostTrafficRender")
local nodes = {}
local rays = 0
map = { getMap = function() return { nodes = nodes } end }
vec3 = function(x, y, z) return { x = x, y = y, z = z } end
castRayStatic = function() rays = rays + 1; return 3 end

for _, offset in ipairs({ 0, 2500, 5000 }) do
    for line = 1, 3 do
        for i = -12, 12 do
            local id = offset .. ":" .. line .. ":" .. i
            nodes[id] = { pos = vec3(offset + i * 50, line * 12, 3), radius = 4,
                links = i < 12 and { [offset .. ":" .. line .. ":" .. (i + 1)] = { inNode = id } } or {} }
        end
    end
end
assert(roads.build())
do
    local real = { 1, 150, 120, 90, 120, 1 }
    local near = { 2, 2000, 120, 90, 120, 1 }
    local far = { 3, 3000, 120, 90, 120, 1 }
    sim.setFoci({ { 1, 0, 0 } })
    sim.restore({ { 1, 25000, 120, 90, 120, 1 }, near, far })
    sim.fill(2)
    assert(not sim.pose(1) and sim.pose(2) and sim.pose(3), "fixture culls ID 1 before pause")
    sim.pause(1, real)
    sim.pause(1, real)
    sim.advanceStep(0.1, 1, 4)
    sim.fill(2)
    assert(#sim.snapshot() == 2 and sim.pose(2) and not sim.pose(3), "a missing REAL ID still occupies the global budget")
    sim.fill(0)
    local reserved = sim.snapshot()
    assert(#reserved == 1 and reserved[1][1] == 1, "zero limit keeps the REAL reservation")
    sim.resume(1, 999990, 999990, 90, 100, 1)
    assert(#sim.snapshot() == 0, "a late resume outside the road network frees the reserve")

    sim.pause(1, real)
    assert(#sim.fill(2, 1) == 0, "a reserve with a pose also occupies the focus quota")
    sim.resume(1, 999990, 999990, 90, 100, 1)
    sim.pause(4)
    assert(#sim.fill(1) == 0, "a pause without a pose still reserves capacity and the ID")
    math.randomseed(19)
    local spawned = sim.fill(2)
    assert(#spawned == 1 and spawned[1] > 4, "fill cannot reuse the reserved ID")
    sim.resume(4, real[2], real[3], real[4], real[5], real[6])
    assert(sim.pose(4), "resume on a road replaces the reserve with a live track")
    sim.reset()
end
do
    local left = { 1, 2500, 120, 90, 120, 0 }
    local right = { 2, 27500, 120, 90, 120, 0 }
    sim.setFoci({ { 1, 0, 0 }, { 2, 2500, 0 } })
    sim.restore({ left, right })
    assert(#sim.snapshot() == 2, "both manual quotas are full with room under the global limit")

    local nearby, nearbyCalls = roads.nearby, 0
    roads.nearby = function(...)
        nearbyCalls = nearbyCalls + 1
        return nearby(...)
    end
    assert(#sim.fill(3, 1) == 0 and nearbyCalls == 0, "full manual quotas skip road lookup")

    sim.restore({ left })
    math.randomseed(19)
    local spawned = sim.fill(3, 1)
    assert(nearbyCalls > 0 and #spawned == 1, "a focus below quota still looks up roads and spawns")
    local x = sim.pose(spawned[1])
    assert(math.abs(x - 2500) < 340, "spawn goes to the focus below quota")
    roads.nearby = nearby
    sim.reset()
end
do
    local rows = {}
    for id = 1, 10 do rows[id] = { id, id * 300, 120, 90, 120, 1 } end
    for _, limits in ipairs({ { 10, 3 }, { 3, 10 } }) do
        sim.setFoci({ { 1, 0, 0 } })
        sim.restore(rows)
        sim.pause(10)
        sim.fill(10, 10, false)
        assert(#sim.snapshot() == 10, "manual limit fixture starts full")

        local limit, perPlayer = unpack(limits)
        assert(#sim.fill(limit, perPlayer, false) == 0)
        assert(#sim.snapshot() == 6 and sim.pose(5) and not sim.pose(6) and sim.pose(10),
            "manual trim removes only the four farthest unpaused ghosts in one fill")
        assert(#sim.fill(limit, perPlayer, false) == 0)
        assert(#sim.snapshot() == 3 and sim.pose(1) and sim.pose(2) and sim.pose(10),
            "manual trim converges while retaining the paused track")

        assert(#sim.fill(0, perPlayer, false) == 0)
        local remaining = sim.snapshot()
        assert(#remaining == 1 and remaining[1][1] == 10, "zero global limit only retains the paused track")
        sim.reset()
    end
end
do
    local nearby, closest, random = roads.nearby, roads.closest, math.random
    local edge = {
        a = vec3(-200, -7, 3), b = vec3(-136, -7, 3),
        length = 64, dx = 1, dy = 0, lanes = { 0 }, speed = 12,
    }
    roads.nearby = function() return { edge } end
    roads.closest = function(x) return edge, x - edge.a.x, 1 end

    local function fillAt(xs, limit, automatic)
        local attempt = 0
        math.random = function(maximum)
            if maximum then return 1 end
            attempt = attempt + 1
            local x = xs[attempt] or xs[#xs]
            return (x - edge.a.x) / edge.length
        end
        local spawned = sim.fill(limit, limit, automatic)
        math.random = random
        return spawned
    end

    sim.setFoci({ { 1, 0, 0 } })
    sim.restore({ { 1, -1810, -50, 90, 120, 1 } })
    -- The first candidate is in a diagonally adjacent cell. The last is exactly 6 m from the first spawn.
    local spawned = fillAt({ -179, -175, -174, -169 }, 3)
    assert(#spawned == 2 and sim.pose(spawned[1]) == -175 and sim.pose(spawned[2]) == -169,
        "fill rejects points within 6 m of existing and newly spawned cars")

    sim.setCatalog({ {}, { length = 14.6, weight = 0.01 } })
    sim.restore({ { 1, -1810, -70, 90, 120, 2 } })
    spawned = fillAt({ -172, -169 }, 2)
    assert(#spawned == 1 and sim.pose(spawned[1]) == -169,
        "a standard car needs 11 m to a 14.6 m car when spawning")
    sim.setCatalog({ { length = 14.6 } })
    sim.restore({})
    spawned = fillAt({ -181, -169, -164 }, 2)
    assert(#spawned == 2 and sim.pose(spawned[1]) == -181 and sim.pose(spawned[2]) == -164,
        "two long spawns need 16 m between them, including within one fill")
    sim.setCatalog()

    sim.setFoci({ { 1, 0, 0 }, { 2, -360, 0 } })
    sim.restore({ { 1, -1790, -70, 90, 120, 1 }, { 2, -1500, -70, 90, 120, 1 },
        { 3, -1600, -70, 90, 120, 1 } })
    spawned = fillAt({ -181 }, 3, true)
    assert(not sim.pose(1) and #spawned == 1 and sim.pose(spawned[1]) == -181,
        "a car trimmed to rebalance quotas does not block a spawn in the other focus")

    sim.setFoci({ { 1, 0, 0 } })
    sim.restore({ { 1, -1790, -70, 90, 120, 1 } })
    sim.pause(1)
    spawned = fillAt({ -179 }, 2)
    assert(sim.pose(1) == -179 and #spawned == 1 and sim.pose(spawned[1]) == -179,
        "a paused car does not block a spawn")
    roads.nearby, roads.closest = nearby, closest
    sim.reset()
end
math.randomseed(19)
sim.setFoci({ { 1, 0, 0 }, { 2, 2500, 0 } })
for _ = 1, 100 do sim.fill(36) end
local rows = sim.snapshot()
local left, right, seen = 0, 0, {}
for _, row in ipairs(rows) do
    assert(not seen[row[1]])
    seen[row[1]] = true
    if row[2] > 12500 then right = right + 1 else left = left + 1 end
end
assert(left > 5 and right > 5 and #rows <= 36, "both bubbles populated within budget")
do
    sim.reset()
    sim.setFoci({ { 1, 0, 0 } })
    for _ = 1, 60 do sim.fill(100, 10, true) end
    assert(#sim.snapshot() == 100, "one focus uses the entire automatic quota")
    sim.setFoci({ { 1, 0, 0 }, { 2, 2500, 0 }, { 3, 5000, 0 } })
    for _ = 1, 60 do sim.fill(100, 10, true) end
    local counts = { 0, 0, 0 }
    for _, row in ipairs(sim.snapshot()) do
        local index = math.floor(row[2] / 25000 + 0.5) + 1
        counts[index] = counts[index] + 1
    end
    assert(counts[1] == 34 and counts[2] == 33 and counts[3] == 33, "automatic quotas rebalance after players join")
    sim.reset()
end
assert(rays == 0, "simulation has no raycasts")
sim.restore(rows)
assert(#sim.snapshot() == #rows, "handoff projects existing IDs onto lanes")
sim.restore({ { 1, -4000, 100, 90, 120, 0 }, { 2, 25000, 100, 90, 120, 0 } })
sim.setFoci({ { 1, -75, 0 }, { 2, 75, 0 } })
sim.fill(36)
seen = {}
for _, row in ipairs(sim.snapshot()) do
    assert(not seen[row[1]])
    seen[row[1]] = true
end
assert(seen[1] and not seen[2], "keep if near either converging focus; cull distant bubble")
do
    sim.reset()
    sim.setSettings({ ghostSpawnRadius = 400, ghostMinDist = 275 })
    sim.setFoci({ { 1, 0, 0 }, { 2, 2500, 0 } })
    assert(#sim.fill(30, 0) == 0)
    for _ = 1, 30 do sim.fill(30, 2) end
    local byFocus = { [0] = 0, [2500] = 0 }
    for _, row in ipairs(sim.snapshot()) do
        local focus = row[2] < 12500 and 0 or 2500
        local d = math.sqrt((row[2] / 10 - focus) ^ 2 + (row[3] / 10) ^ 2)
        assert(d >= 275 and d <= 400)
        byFocus[focus] = byFocus[focus] + 1
    end
    assert(byFocus[0] == 2 and byFocus[2500] == 2, "existing cars count toward each focus's spawn limit")
    local kept = sim.snapshot()[1][1]
    sim.pause(kept)
    sim.fill(0, 0)
    assert(#sim.snapshot() == 1 and sim.snapshot()[1][1] == kept, "trimming preserves the active lease")
    sim.reset()
    sim.setSettings({ ghostSpawnRadius = 200, ghostMinDist = 300 })
    sim.setFoci({ { 1, 0, 0 } })
    for _ = 1, 30 do sim.fill(1) end
    assert(#sim.snapshot() == 1, "legacy settings still allow spawning inside the radius")
    sim.setSettings()
    sim.reset()
end
local edge = roads.closest(10, 10, 1, 0, 10)
assert(edge and edge.dx > 0)
sim.advance(0.1)
assert(rays == 0)

do
    local startX, startY, sharedEdge, sharedSlice
    for x = -590, 510, 50 do
        local edge, _, lane = roads.closest(x, 12, 1, 0, 10)
        sharedEdge = edge
        sharedSlice = (sharedEdge.id + lane) % 4 + 1
        if sharedSlice > 1 then startX, startY = x, 12; break end
    end
    assert(startX)
    local rows = {}
    for id = 1, 4 do rows[id] = { id, (startX + (id - 1) * 9) * 10, startY * 10, 90, 100, 1 } end
    local otherX
    for x = -590, 510, 50 do
        local otherEdge, _, otherLane = roads.closest(x, 36, 1, 0, 10)
        if (otherEdge.id + otherLane) % 4 + 1 ~= sharedSlice then otherX = x; break end
    end
    assert(otherX)
    rows[5] = { 5, otherX * 10, 360, 90, 100, 1 }

    sim.restore(rows)
    local before = {}
    for id = 1, #rows do before[id] = sim.pose(id) end
    local moved = {}
    local leaderMovedFirst = false
    sim.setSignals(setmetatable({}, { __index = function(_, node)
        if node == sharedEdge.from and sim.pose(4) > before[4] and sim.pose(1) == before[1] then
            leaderMovedFirst = true
        end
    end }))
    for slice = 1, 4 do
        sim.advanceStep(0.1, slice, 4)
        for id = 1, #rows do
            local x = sim.pose(id)
            if x ~= before[id] then
                assert(not moved[id], "each ghost moves only once per cycle")
                moved[id], before[id] = slice, x
            end
        end
    end
    assert(leaderMovedFirst, "the lane leader moves before the follower")
    for id = 1, 4 do assert(moved[id] == sharedSlice, "a lane moves together") end
    assert(moved[5] and moved[5] ~= sharedSlice, "another lane advances in its own slice")
    sim.setSignals(nil)

    sim.restore(rows)
    sim.advanceStep(0.1, 1, 4)
    local pausedX = sim.pose(2)
    sim.pause(2)
    sim.resume(3, 999990, 999990, 90, 100, 1)
    sim.resume(4, (startX + 29) * 10, startY * 10, 90, 100, 1)
    local resumedX = sim.pose(4)
    for slice = 2, 4 do sim.advanceStep(0.1, slice, 4) end
    assert(sim.pose(1) > startX and sim.pose(2) == pausedX and not sim.pose(3) and sim.pose(4) == resumedX,
        "cached slices skip paused, removed and replaced ghosts")
    for slice = 1, 4 do sim.advanceStep(0.1, slice, 4) end
    assert(sim.pose(4) > resumedX, "the next cycle indexes the replacement ghost")

    sim.restore({ rows[5] })
    sim.advance(0.1)
    local atomicX = sim.pose(5)
    sim.restore({ rows[5] })
    for slice = 1, 4 do sim.advanceStep(0.1, slice, 4) end
    assert(sim.pose(5) == atomicX and atomicX > otherX, "the atomic step still advances immediately by the full dt")

    sim.restore({ rows[1] })
    local _, _, lane = roads.closest(startX, startY, 1, 0, 10)
    local resizedSlice = (sharedEdge.id + lane) % 8 + 1
    assert(resizedSlice > 1)
    sim.advanceStep(0.1, 1, 4)
    sim.resume(1, rows[1][2], rows[1][3], rows[1][4], rows[1][5], rows[1][6])
    local replacementX, movedX = sim.pose(1), nil
    for slice = 2, 8 do
        sim.advanceStep(0.1, slice, 8)
        if slice < resizedSlice then
            assert(sim.pose(1) == replacementX, "resizing keeps the replacement in its new slice")
        elseif slice == resizedSlice then
            movedX = sim.pose(1)
            assert(movedX > replacementX, "resizing reindexes the replacement between slices")
        else
            assert(sim.pose(1) == movedX, "the replacement only moves once after resizing")
        end
    end
    sim.reset()
end

do
    for _, automatic in ipairs({ false, true }) do
        sim.reset()
        sim.setFoci({ { 1, 0, 0 }, { 2, 2500, 0 } })
        sim.restore({ { 1, 2000, 120, 90, 120, 1 } })
        sim.pause(1)
        sim.pause(2, { 2, 2010, 120, 90, 120, 1 })
        local function populations()
            local first, second = 0, 0
            for _, row in ipairs(sim.snapshot()) do
                if row[2] < 12500 then first = first + 1 else second = second + 1 end
            end
            return first, second
        end
        local function fillDensity(scale)
            for _ = 1, 30 do sim.fill(20, 10, automatic, scale) end
            return populations()
        end
        math.randomseed(19)
        local first, second = fillDensity(2)
        assert(first == 10 and second == 10, "daytime density keeps the original budget")
        sim.fill(20, 10, automatic, 0.4)
        assert(#sim.snapshot() == 16, "a night density drop trims at most four moving ghosts")
        first, second = fillDensity(0.4)
        assert(first == (automatic and 7 or 5) and second == (automatic and 4 or 5),
            "night density clamps at half and automatic mode shares the remaining moving budget")
        assert(sim.pose(1), "night trim keeps the paused projected ghost")
        local found
        for _, row in ipairs(sim.snapshot()) do if row[1] == 2 then found = row end end
        assert(found and found[2] == 2010, "night trim keeps the REAL reservation")
        first, second = fillDensity(1)
        assert(first == 10 and second == 10, "daytime density restores both focus quotas")
    end
    sim.reset()
end

do
    local previousNodes = nodes
    local function road(layout, following, turn)
        local h = #layout * 2
        nodes = {
            a = { pos = vec3(0, 0, 3), radius = h,
                links = { b = { inNode = "a", oneWay = not layout:find("-"), lanes = layout, speedLimit = 24 } } },
            b = { pos = vec3(950, 0, 3), radius = h,
                links = { c = { inNode = "b", oneWay = true, lanes = following or layout, speedLimit = 24 } } },
            c = { pos = vec3(turn and 950 or 1200, turn or 0, 3), radius = h },
        }
        assert(roads.build())
    end
    local function row(id, x, y, speed)
        return { id, x * 10, y * 10, 90, speed * 10, 1 }
    end
    local function snapshotRow(id, flags)
        for _, r in ipairs(sim.snapshot(flags)) do if r[1] == id then return r end end
    end
    local function flag(id, value)
        return math.floor((snapshotRow(id, true)[7] or 0) / value) % 2 == 1
    end
    local function pair()
        sim.restore({ row(1, 136, -2, 14), row(2, 100, -2, 22) })
    end
    road("++")
    sim.setSettings({ ghostOvertake = 1 })
    pair()
    local outbound, settled, returning, returned
    local previousY = -2
    for i = 1, 190 do
        for slice = 1, 4 do sim.advanceStep(0.1, slice, 4) end
        local x, y = sim.pose(2)
        assert(math.abs(y - previousY) <= 0.181, "lateral movement is limited in every slice cycle")
        previousY = y
        if not outbound and flag(2, 2) then outbound = i end
        if outbound and not settled and not flag(2, 2) then
            assert(y > 1.7, "left lane change settles smoothly in the target lane")
            settled = i
        end
        if not returning and flag(2, 4) then
            assert(settled and i - settled >= 50 and x > sim.pose(1), "return waits five seconds and clears the slower car")
            returning = i
        end
        if returning and not flag(2, 4) then
            assert(y < -1.7, "right lane change returns to the original lane")
            returned = i
            break
        end
        assert(#snapshotRow(2) == 6 and #snapshotRow(2, false) == 6, "default rows always retain six fields")
    end
    assert(outbound and returned, "a clear lane allows the driver to pass and return")

    pair()
    sim.advance(0.1)
    assert(flag(2, 2), "fixture begins an overtake immediately")
    sim.setObstacles({ { x = 102, y = 2 } })
    sim.advance(0.1)
    assert(not flag(2, 2) and flag(2, 1), "a suddenly blocked target lane aborts and brakes")
    sim.setObstacles()

    pair()
    sim.advance(0.1)
    sim.restore(sim.snapshot(true))
    assert(not flag(2, 2) and #snapshotRow(2, true) == 6, "restore drops pending changes and light flags")
    sim.advance(0.1)
    assert(flag(2, 2), "restore allows the lane to be reserved again")
    sim.pause(2)
    assert(not flag(2, 2), "a paused car does not signal a lane change")
    sim.resume(2, 1000, -20, 90, 220, 1)
    assert(not flag(2, 2) and #snapshotRow(2, true) == 6, "resume drops pending changes and light flags")

    local function blocked(extra, message)
        sim.restore({ row(1, 136, -2, 14), row(2, 100, -2, 22), extra })
        sim.advance(0.1)
        assert(not flag(2, 2), message)
    end
    blocked(row(3, 76, 2, 34), "a fast rear neighbor makes the target slot unsafe")
    blocked(row(3, 151, -2, 14), "a tightly spaced second leader rules out a single-car pass")
    sim.setObstacles({ { x = 76, y = 2, hx = 1, hy = 0, speed = 34 } })
    blocked(nil, "a fast real rear neighbor also makes the target slot unsafe")
    sim.setObstacles()
    sim.setSettings({ ghostOvertake = 0 })
    blocked(nil, "zero disables overtaking on an otherwise clear road")
    sim.setSettings({ ghostOvertake = 1 })
    for _, action in ipairs({ 2, 3 }) do
        sim.setSignals({ a = { b = { { pos = vec3(166, 0, 3), action = action } } } })
        blocked(nil, action == 2 and "red rules out an overtake" or "a stop sign rules out an overtake")
    end
    sim.setSignals(nil)
    road("++", "+")
    blocked(nil, "the next edge narrows to one lane")
    road("+-+", "++")
    sim.restore({ row(1, 136, -4, 14), row(2, 100, -4, 22) })
    sim.advance(0.1)
    assert(not flag(2, 2), "the change cannot cross an oncoming lane")

    road("+++")
    local competitors = { row(1, 136, -4, 14), row(2, 100, -4, 22),
        row(6, 136, 4, 14), row(7, 100, 4, 22) }
    sim.restore(competitors)
    local moves, before = {}, { [2] = 100, [7] = 100 }
    for slice = 1, 4 do
        sim.advanceStep(0.1, slice, 4)
        for _, id in ipairs({ 2, 7 }) do
            local x = sim.pose(id)
            if x ~= before[id] then
                assert(not moves[id], "a reservation never adds a second move to the same cycle")
                moves[id], before[id] = true, x
            end
        end
    end
    assert(moves[2] and moves[7] and flag(2, 2) ~= flag(7, 4), "only one car reserves the shared middle slot")
    sim.restore(competitors)
    local replaced
    for slice = 1, 4 do
        sim.advanceStep(0.1, slice, 4)
        if not replaced and (flag(2, 2) or flag(7, 4)) then
            replaced = flag(2, 2) and 2 or 7
            sim.resume(replaced, 999990, 999990, 90, 220, 1)
        end
    end
    assert(replaced and not sim.pose(replaced) and (replaced == 2 and flag(7, 4) or replaced == 7 and flag(2, 2)),
        "resume invalidates the old reservation before the remaining slices")

    road("++")
    local crossing = { playerId = 1, x = 132, y = 11, hx = 0, hy = -1, speed = 10 }
    local function reaction(enabled, obstacle)
        sim.setSettings({ ghostOvertake = 0, ghostPlayerReaction = enabled })
        sim.restore({ row(2, 100, -2, 25) })
        sim.setObstacles({ obstacle })
        sim.advance(0.2)
        return snapshotRow(2)[5]
    end
    assert(reaction(true, crossing) < reaction(false, crossing), "the player crossing the actual corridor reduces speed")
    local oncoming = { playerId = 1, x = 132, y = 2, hx = -1, hy = 0, speed = 25 }
    assert(reaction(true, oncoming) == reaction(false, oncoming), "normal oncoming traffic causes no extra reaction")
    local movingAway = { playerId = 1, x = 132, y = 11, hx = 0, hy = 1, speed = 10 }
    assert(reaction(true, movingAway) == reaction(false, movingAway), "a player leaving the corridor causes no extra reaction")
    local later = { playerId = 1, x = 132, y = 22, hx = 0, hy = -1, speed = 6 }
    assert(reaction(true, later) == reaction(false, later), "a crossing after the ghost has passed causes no extra reaction")
    local ai = { x = crossing.x, y = crossing.y, hx = crossing.hx, hy = crossing.hy, speed = crossing.speed }
    assert(reaction(true, ai) == reaction(false, ai), "real traffic without a player ID causes no extra reaction")
    local focus = { x = 132, y = 11 }
    assert(reaction(true, focus) == reaction(false, focus), "a positional focus causes no extra reaction")
    local reactedSpeed = reaction(true, crossing)
    sim.setObstacles()
    sim.advance(0.1)
    assert(snapshotRow(2)[5] < reactedSpeed, "reaction briefly remains after the obstacle clears")
    for _ = 1, 7 do sim.advance(0.1) end
    local recoveringSpeed = snapshotRow(2)[5]
    for _ = 1, 10 do sim.advance(0.1) end
    assert(snapshotRow(2)[5] > recoveringSpeed, "reaction decays and the ghost accelerates again")

    sim.setSettings()
    sim.setObstacles({ { x = 121, y = -2 } })
    sim.restore({ row(2, 100, -2, 22) })
    assert(#snapshotRow(2, true) == 6, "zero flags are omitted")
    sim.advance(0.1)
    assert(snapshotRow(2, true)[7] == 1 and #snapshotRow(2) == 6, "braking appends only bit 1")
    sim.setObstacles()
    sim.advance(0.3)
    assert(snapshotRow(2, true)[7] == 1, "the brake bit holds after deceleration ends")
    sim.advance(0.11)
    assert(#snapshotRow(2, true) == 6, "the brake bit expires after the minimum hold")
    sim.restore({ row(2, 100, -2, 0) })
    sim.setSignals({ a = { b = { { pos = vec3(103.5, -2, 3), action = 2 } } } })
    for _ = 1, 10 do sim.advance(0.1) end
    assert(snapshotRow(2, true)[5] == 0 and snapshotRow(2, true)[7] == 1, "held red-light waits keep the brake bit")
    sim.setSignals(nil)
    for _, turn in ipairs({ 100, -100 }) do
        road("++", "++", turn)
        sim.restore({ row(2, 940, -2, 4) })
        sim.advance(0.1)
        assert(snapshotRow(2, true)[7] == (turn > 0 and 2 or 4), "planned turns set the matching blinker bit")
        for _ = 1, 30 do sim.advance(0.1) end
        assert(not flag(2, 2) and not flag(2, 4), "turn blinkers clear after entering the new edge")
    end
    sim.reset()
    nodes = previousNodes
    assert(roads.build())
end

nodes = {
    a = { pos = vec3(-50, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(0, 0, 3), links = { c = { inNode = "b", oneWay = true } } },
    c = { pos = vec3(50, 0, 3) },
    d = { pos = vec3(0, -20, 3), links = { e = { inNode = "d", oneWay = true } } },
    e = { pos = vec3(0, 40, 3) },
}
assert(roads.build())
local function states()
    local result = {}
    for _, row in ipairs(sim.snapshot()) do result[row[1]] = row end
    return result
end

sim.restore({ { 1, -30, 0, 90, 140, 0 }, { 2, 20, 0, 90, 0, 0 } })
sim.advance(0.15)
local cars = states()
assert(cars[1][5] == 0 and cars[1][2] == -30, "stop behind a ghost on the next edge")

sim.restore({ { 1, -260, 0, 90, 140, 0 } })
sim.setObstacles({ { x = -5, y = 0, hx = 0, hy = 1, speed = 0 } })
sim.advance(0.15)
assert(states()[1][5] < 140, "brake for a stationary player even with a different heading")
for _ = 1, 60 do sim.advance(0.15) end
cars = states()
assert(cars[1][5] == 0 and cars[1][2] <= -110, "stop with space before the player's car")
sim.setObstacles({ { x = -5, y = 0 } })
sim.restore({ { 1, -100, 0, 90, 100, 0 } })
sim.advance(0.15)
assert(states()[1][5] == 0, "a focus without heading is still an obstacle")
sim.setObstacles({})

sim.restore({ { 1, -40, 0, 90, 0, 0 }, { 2, 0, -40, 0, 0, 0 } })
sim.advance(0.15)
cars = states()
assert(cars[1][5] > 0 and cars[2][5] == 0, "only the lower ID proceeds at equal crossing distances")
for _ = 1, 40 do sim.advance(0.15) end
cars = states()
assert(cars[1][2] > 0 and cars[2][3] > 0, "both ghosts eventually clear the intersection")

sim.restore({ { 1, -200, 0, 90, 360, 0 }, { 2, -120, 0, 90, 0, 0 } })
sim.advance(0.15)
cars = states()
assert(cars[2][2] - cars[1][2] >= 60, "a fast follower cannot close the same-edge gap below six metres")

sim.restore({ { 1, -160, 0, 90, 100, 0 }, { 2, -120, 0, 90, 0, 0 } })
sim.advance(0.15)
assert(states()[1][2] == -160 and states()[1][5] == 0, "an overlapping follower stops without rolling back")

-- A crossing beyond 20 m still limits a fast approach without immediately braking at 1 g.
sim.restore({ { 1, -310, 0, 90, 140, 0 }, { 2, 0, -40, 0, 0, 0 } })
sim.advance(0.15)
local crossingSpeed = states()[1][5]
assert(crossingSpeed > 125 and crossingSpeed < 140, "a fast ghost yields smoothly at braking distance")

nodes = {
    a = { pos = vec3(240, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(250, 0, 3) },
}
assert(roads.build())
sim.reset()
sim.setFoci({ { 1, 0, 0 } })
sim.setObstacles({ { x = 245, y = 0 } })
assert(#sim.fill(1) == 0, "do not spawn beside a real car")
sim.setObstacles({})
assert(#sim.fill(1) == 1, "the same road can spawn traffic once clear")

-- Real car parked sideways across the lane (lateral = 3.0 m) still stops approaching ghost.
nodes = {
    a = { pos = vec3(-60, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(0, 0, 3), links = { c = { inNode = "b", oneWay = true }, d = { inNode = "b", oneWay = true } } },
    c = { pos = vec3(0, 50, 3) },
    d = { pos = vec3(60, 0, 3) },
}
assert(roads.build())
sim.reset()
sim.setObstacles({ { x = -10, y = 3.0, hx = 0, hy = 1, speed = 0 } })
sim.restore({ { 1, -350, 0, 90, 140, 0 } })
for _ = 1, 60 do sim.advance(0.15) end
cars = states()
assert(cars[1][5] == 0 and cars[1][2] <= -170, "stop before a sideways real car protruding into the lane")

-- Ghost approaching a 90-degree turn stops for a real car parked just past the corner.
nodes = {
    a = { pos = vec3(-50, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(0, 0, 3), links = { c = { inNode = "b", oneWay = true } } },
    c = { pos = vec3(0, 50, 3) },
}
assert(roads.build())
sim.reset()
sim.setObstacles({ { x = 0, y = 8, hx = 0, hy = 1, speed = 0 } })
sim.restore({ { 1, -180, 0, 90, 120, 0 } })
for _ = 1, 50 do sim.advance(0.15) end
cars = states()
assert(cars[1][5] == 0 and cars[1][2] <= 0, "stop before turning into a real car on the next edge")

-- Graph junction (#edge.next >= 2) yields to a real car occupying the intersection.
nodes = {
    a = { pos = vec3(-50, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(0, 0, 3), links = { c = { inNode = "b", oneWay = true }, d = { inNode = "b", oneWay = true } } },
    c = { pos = vec3(50, 0, 3) },
    d = { pos = vec3(0, 50, 3) },
}
assert(roads.build())
sim.reset()
sim.setObstacles({ { x = 3, y = 3.5, hx = 1, hy = 0, speed = 0 } })
sim.restore({ { 1, -200, 0, 90, 100, 0 } })
for _ = 1, 50 do sim.advance(0.15) end
cars = states()
assert(cars[1][5] == 0 and cars[1][2] <= -60, "yield before entering an occupied junction")
sim.setObstacles({})

do
    local function runApproach(obstacle)
        sim.restore({ { 1, -200, 0, 90, 100, 0 } })
        sim.setObstacles({ obstacle })
        for _ = 1, 50 do sim.advance(0.15) end
        return states()[1]
    end
    for _, vy in ipairs({ 0, -3, 1.6 }) do
        local row = runApproach({ x = 0, y = -8, hx = 0, hy = vy < 0 and -1 or 1, vx = 0, vy = vy })
        assert(row[2] > 0 or row[3] > 0, "side-road traffic outside the core cannot block without an imminent crossing")
    end
    local row = runApproach({ x = 0, y = -8, hx = 0, hy = 1, vx = 0, vy = 3 })
    assert(row[5] == 0 and row[2] <= -60, "a real vehicle approaching the conflict in four seconds still gets priority")
    sim.setObstacles({})
end

-- Traffic signal red light stops the ghost before the stop line.
sim.setSignals({ a = { b = { { action = 2, pos = vec3(-5, 0, 3) } } } })
sim.restore({ { 1, -250, 0, 90, 120, 0 } })
for _ = 1, 50 do sim.advance(0.15) end
cars = states()
assert(cars[1][5] == 0 and cars[1][2] <= -80, "stop at a red traffic signal")
sim.setSignals(nil)

do
    local function queueGap(length, sliced)
        sim.reset()
        sim.setCatalog({ {}, { length = length } })
        sim.setSignals({ a = { b = { { action = 2, pos = vec3(-5, 0, 3) } } } })
        sim.restore({ { 1, -85, 0, 90, 0, 2 }, { 2, -350, 0, 90, 100, 1 } })
        for _ = 1, 120 do
            if sliced then
                for slice = 1, 4 do sim.advanceStep(0.1, slice, 4) end
            else
                sim.advance(0.1)
            end
        end
        local front, rear = sim.pose(1), sim.pose(2)
        assert(states()[1][5] == 0 and states()[2][5] == 0, "the two ghosts settle into a stopped queue")
        return front - rear
    end
    for _, sliced in ipairs({ false, true }) do
        local stock = queueGap(nil, sliced)
        local long = queueGap(14.6, sliced)
        assert(stock >= 6 - 1e-6 and math.abs(long - stock - 5) < 0.25,
            "a long leader adds half of its extra length to the stopped queue gap")
    end
    sim.reset()
end

do
    local function launchTicks(frontId, rearId)
        local light = { action = 2, pos = vec3(-5, 0, 3) }
        sim.restore({ { frontId, -85, 0, 90, 0, 1 }, { rearId, -145, 0, 90, 0, 1 } })
        sim.setSignals({ a = { b = { light } } })
        for _ = 1, 10 do sim.advance(0.05) end
        assert(states()[1][5] == 0 and states()[2][5] == 0, "both cars wait at red")
        light.action = 0
        local front, rear
        for tick = 1, 40 do
            sim.advance(0.05)
            local current = states()
            if not front and current[frontId][5] > 0 then front = tick end
            if not rear and current[rearId][5] > 0 then rear = tick end
        end
        assert(front >= 5 and front <= 16 and rear > front, "the red queue launches in a delayed wave")
        return front, rear
    end
    local front, rear = launchTicks(2, 1)
    local sameFront, sameRear = launchTicks(2, 1)
    assert(front == sameFront and rear == sameRear, "reaction timing is repeatable for the same ghost IDs")
    assert(launchTicks(1, 2) > front, "changing the ID of the first driver changes the reaction time")
    sim.reset()
end

do
    local signal = { action = 1, pos = vec3(-5, 0, 3) }
    local mapSignals = { a = { b = { signal } } }
    sim.setSignals(mapSignals)
    -- 20 m is within the comfortable yellow commit distance but outside the red dilemma zone.
    sim.restore({ { 1, -285, 0, 90, 140, 0 } })
    sim.advance(0.15)
    signal.action = 2
    local startX = states()[1][2]
    for _ = 1, 12 do sim.advance(0.15) end
    assert(startX < -85 and states()[1][2] > -85 and states()[1][5] > 0, "red honors a committed yellow")

    -- A newly red light at the stop line cannot slam a moving ghost to zero.
    sim.restore({ { 1, -85, 0, 90, 140, 0 } })
    sim.advance(0.15)
    assert(states()[1][2] > -85 and states()[1][5] > 125, "red too close to brake safely allows the ghost to continue")

    signal.action = 1
    sim.restore({ { 1, -285, 0, 90, 140, 0 } })
    sim.advance(0.15)
    sim.setSignals(nil)
    signal.action = 2
    sim.setSignals(mapSignals)
    for _ = 1, 50 do sim.advance(0.15) end
    assert(states()[1][5] == 0 and states()[1][2] <= -85, "clearing the signals drops the earlier yellow commitment")
    sim.setSignals(nil)
end

-- Spawn ring keeps new ghosts in [140, 340] m and despawns past 420 m.
nodes = {
    nearA = { pos = vec3(80, 0, 3), links = { nearB = { inNode = "nearA", oneWay = true } } },
    nearB = { pos = vec3(100, 0, 3) },
    midA = { pos = vec3(180, 0, 3), links = { midB = { inNode = "midA", oneWay = true } } },
    midB = { pos = vec3(280, 0, 3) },
    farA = { pos = vec3(380, 0, 3), links = { farB = { inNode = "farA", oneWay = true } } },
    farB = { pos = vec3(400, 0, 3) },
}
assert(roads.build())
sim.reset()
sim.setFoci({ { 1, 0, 0 } })
for _ = 1, 30 do sim.fill(10) end
for _, row in ipairs(sim.snapshot()) do
    local d = math.sqrt((row[2] / 10) ^ 2 + (row[3] / 10) ^ 2)
    assert(d >= 140 and d <= 340, "spawned ghost sits inside the 140-340 m ring")
end
assert(#sim.snapshot() > 0)
sim.restore({ { 1, 4500, 0, 90, 100, 0 } })
sim.fill(1)
for _, row in ipairs(sim.snapshot()) do
    assert(row[1] ~= 1, "ghost beyond 420 m despawns")
end

local allocated, deleted, renderDataUpdates = 0, 0, 0
local shown, transformed = 0, 0
local position, lastTransform
MatrixF = function()
    return { setColumn = function(self, index, value) self[index] = { x = value.x, y = value.y, z = value.z } end }
end
ColorF = function(r, g, b, a)
    return { asLinear4F = function() return { r, g, b, a } end }
end
createObject = function(kind)
    assert(kind == "TSStatic")
    allocated = allocated + 1
    return {
        setField = function(_, name, _, value)
            if name == "collisionType" then assert(value == "None") end
        end,
        registerObject = function(self)
            assert(self.dynamic and self.useInstanceRenderData)
        end,
        setTransform = function(_, transform)
            transformed = transformed + 1
            lastTransform = transform
            position = transform[3]
        end,
        updateInstanceRenderData = function() renderDataUpdates = renderDataUpdates + 1 end,
        setHidden = function(self, hidden)
            if not hidden then
                shown = shown + 1
                assert(self.instanceColor[4] == 1 and self.instanceColor1[4] == 1 and self.instanceColor2[4] == 1)
            end
        end,
        delete = function() deleted = deleted + 1 end,
    }
end
scenetree = { findObject = function() end }
nodes = {
    a = { pos = vec3(-20, 12, 3), radius = 4, links = { b = { inNode = "a" } } },
    b = { pos = vec3(20, 12, 3), radius = 4 },
}
assert(roads.build())
render.receive({ { 3, 0, 100, 359, 100, 0 } })
render.update(0, vec3(0, 0, 3), "traffic.dae")
assert(allocated == 1 and rays == 4 and position.z == 3)
render.update(0.2)
render.receive({ { 3, 80, 100, 1, 100, 0 } })
render.update(0.1, vec3(0, 0, 3), "traffic.dae")
local pose = render.getPose(3)
assert(math.abs(pose.x - 4) < 0.01 and math.abs(pose.yaw - 360) < 0.001, "halfway through a 5 Hz frame")
render.hideGhost(3)
render.update(0, vec3(0, 0, 3), "traffic.dae")
render.showGhost(3)
render.update(0, vec3(0, 0, 3), "traffic.dae")
assert(allocated == 1 and renderDataUpdates >= 1, "TSStatic reused across visibility changes and refreshes instance color")
local raysBeforeShell = rays
render.setShell(3, 12, 14, 5, 1, 0)
render.update(0, vec3(0, 0, 3), "traffic.dae")
assert(rays == raysBeforeShell and position.x == 12 and position.y == 14 and position.z == 5, "shell draws directly without raycast")
render.receive({})
local transformsBeforeShell = transformed
render.update(0, vec3(0, 0, 3), "traffic.dae")
assert(transformed == transformsBeforeShell + 1 and position.x == 12 and position.y == 14 and position.z == 5,
    "shell draws without a snapshot row")
render.hideGhost(3)
render.setShell(3, 12, 14, 5, 1, 0)
render.update(0, vec3(0, 0, 3), "traffic.dae")
assert(transformed == transformsBeforeShell + 1, "shell without a track stays hidden")
render.reset()
assert(deleted == allocated, "teardown also deletes pooled TSStatic objects")
do
    local originalCreate = createObject
    local deleteAttempts, activeDeletes = 0, 0
    local failNextDelete = false
    createObject = function(kind)
        local object = originalCreate(kind)
        local setHidden, delete = object.setHidden, object.delete
        object.setHidden = function(self, hidden)
            self.hidden = hidden
            setHidden(self, hidden)
        end
        object.delete = function(self)
            deleteAttempts = deleteAttempts + 1
            if not self.hidden then activeDeletes = activeDeletes + 1 end
            if failNextDelete then
                failNextDelete = false
                error("TSStatic already deleted")
            end
            delete(self)
        end
        return object
    end

    local camera = vec3(0, 0, 3)
    local shapes = { "traffic.dae", "custom.dae" }
    local initialAllocated, initialDeleted = allocated, deleted
    for id = 1, 8 do
        render.setShell(id, id, 0, 3, 1, 0, 1)
        render.setShell(id + 8, id, 5, 3, 1, 0, 2)
    end
    render.update(0, camera, shapes)
    assert(allocated == initialAllocated + 16 and deleteAttempts == 0, "active objects do not count toward the idle cap")
    for id = 2, 8 do
        render.hideGhost(id)
        render.hideGhost(id + 8)
    end
    assert(deleteAttempts == 0, "releasing objects defers trimming until update")

    failNextDelete = true
    render.update(0, camera, shapes)
    assert(deleteAttempts == 1 and deleted == initialDeleted, "update catches a delete error without trimming a second object")
    render.update(0)
    assert(deleteAttempts == 2, "update can trim idle objects without drawing")
    for tick = 3, 6 do
        render.update(0, camera, shapes)
        assert(deleteAttempts == tick, "update trims only one idle object across all shapes")
    end
    render.update(0, camera, shapes)
    assert(deleteAttempts == 6 and deleted == initialDeleted + 5 and activeDeletes == 0,
        "trimming tolerates a delete error and stops at four idle objects per shape")

    local beforeReuse = renderDataUpdates
    for id = 2, 5 do
        render.showGhost(id)
        render.showGhost(id + 8)
        render.setShell(id, id, 0, 3, 1, 0, 1)
        render.setShell(id + 8, id, 5, 3, 1, 0, 2)
    end
    render.update(0, camera, shapes)
    assert(allocated == initialAllocated + 16 and renderDataUpdates == beforeReuse + 8,
        "all four retained objects per shape are reused")
    render.reset()
    assert(deleteAttempts == 16, "reset deletes all remaining objects")
    createObject = originalCreate
end
do
    render.receive({
        { 1, 130, 240, 90, 25, 2 },
        { 2, 160, 280, 0, 0, 1 },
        { 3, 160, 200, 0, 0, 1 },
        { 4, 110, 210, 0, 0, 1 },
        { 5, 100, 200, 0, 0, 3 },
    })
    render.hideGhost(4)
    local center = vec3(10, 20, 100)
    local found = render.nearby(center, 6)
    assert(#found == 2, "nearby excludes hidden ghosts and ghosts at or beyond the radius")
    local byId = {}
    for _, entry in ipairs(found) do byId[entry.id] = entry end
    assert(byId[1] and byId[5], "nearby returns the visible ghosts inside the radius")
    local entry = byId[1]
    local p = entry.pose
    assert(entry.distance == 25 and p.x == 13 and p.y == 24 and p.yaw == 90
        and p.speed == 2.5 and p.cfgIdx == 2, "nearby returns squared XY distance and a full pose")
    assert(byId[5].distance == 0 and byId[5].pose.cfgIdx == 3, "nearby includes a ghost at the center")
    render.update(5)
    assert(#render.nearby(center, 6) == 2, "nearby still uses a snapshot at exactly five seconds")
    render.update(0.01)
    assert(#render.nearby(center, 6) == 0, "nearby ignores snapshots older than five seconds")
    render.reset()
end
do
    local closest, profile = roads.closest, roads.profile
    local searches, profiles, polls, cameraReads = 0, 0, 0, 0
    roads.closest = function(...)
        searches = searches + 1
        return closest(...)
    end
    roads.profile = function(...)
        profiles = profiles + 1
        return profile(...)
    end
    core_environment = { getLightState = function() polls = polls + 1; return { isNight = false } end }
    local heading, camera = 2, vec3(-100, 12, 3)
    getCameraForward = function() cameraReads = cameraReads + 1; return vec3(heading, 0, 1) end
    local initialShown, initialAllocated = shown, allocated
    roads.beginFrame()
    render.receive({ { 1, 0, 120, 90, 0, 1 } })
    render.update(0, camera, "traffic.dae")
    render.receive({ { 1, 3, 120, 90, 0, 1 } })
    render.update(0.1, camera, "traffic.dae")
    render.update(0.1, camera, "traffic.dae")
    assert(searches == 1 and profiles == 1 and shown == initialShown + 1 and polls == 1,
        "small movements reuse the road, profile and visibility across snapshots")
    heading = -2
    local previousTransforms = transformed
    render.receive({ { 1, 3, 120, 90, 0, 1 }, { 2, 20, 120, 90, 0, 1 } })
    render.update(0.1, camera, "traffic.dae")
    assert(searches == 1 and profiles == 1 and transformed == previousTransforms and allocated == initialAllocated + 1
        and not render.getHandoffPose(1), "ghosts over 80 m behind the camera are hidden without road work or allocation")
    heading = 2
    render.update(0.25, camera, "traffic.dae")
    assert(searches == 2 and transformed == previousTransforms + 2 and shown == initialShown + 3
        and allocated == initialAllocated + 2 and polls == 2 and cameraReads == 5,
        "the pooled slot and a new slot are shown on return to view")
    render.hideGhost(1)
    render.showGhost(1)
    render.update(0, camera, "traffic.dae")
    assert(shown == initialShown + 4 and allocated == initialAllocated + 2, "a pooled slot is shown once again")
    previousTransforms = transformed
    getCameraForward = function() return { x = "invalid", y = 1 } end
    render.update(0, camera, "traffic.dae")
    getCameraForward = function() return vec3(0, 0, 1) end
    render.update(0, camera, "traffic.dae")
    assert(transformed == previousTransforms + 4, "invalid and vertical camera directions disable culling")
    render.reset()
    render.update(0, camera, "traffic.dae")
    assert(polls == 3, "reset clears the cached light state")
    render.reset()
    roads.closest, roads.profile, core_environment, getCameraForward = closest, profile, nil, nil
end
do
    local flatNodes, closest = nodes, roads.closest
    local searches = 0
    roads.closest = function(...)
        searches = searches + 1
        return closest(...)
    end
    nodes = {
        a = { pos = vec3(-20, 12, -7), radius = 4, links = { b = { inNode = "a", oneWay = true } } },
        b = { pos = vec3(20, 12, 13), radius = 4 },
    }
    assert(roads.build())
    roads.beginFrame()
    render.receive({ { 2, 0, 120, 90, 0, 1 } })
    render.update(0, vec3(-100, 12, 3), "traffic.dae")
    local x, z = position.x, position.z
    render.receive({ { 2, 15, 120, 90, 0, 1 } })
    render.update(0.12, vec3(-100, 12, 3), "traffic.dae")
    assert(searches == 1 and position.x - x > 0.5 and math.abs(position.z - z - (position.x - x) * 0.5) < 1e-6,
        "a staggered frame corrects the cached profile height on a grade")
    render.update(0.12, vec3(-180, 12, 3), "traffic.dae")
    assert(searches == 1 and math.abs(position.z - z - (position.x - x) * 0.5) < 1e-6,
        "the cached graph height follows the same grade outside profile range")
    render.reset()
    nodes, roads.closest = flatNodes, closest
    assert(roads.build())
end
do
    local surface = roads.surface
    local corner = 0
    roads.surface = function(_, _, z)
        corner = corner + 1
        return corner == 1 and z + 0.6 or z
    end
    roads.beginFrame()
    render.receive({ { 3, 0, 100, 0, 0, 0 } })
    render.update(0, vec3(0, 0, 3), "traffic.dae")
    assert(corner == 4 and math.abs(position.z - 3) < 0.001, "one high corner does not lift the shell")
    assert(math.abs(lastTransform[1].z) < 0.001 and math.abs(lastTransform[2].x) < 0.001,
        "one high corner does not tilt the shell")
    render.reset()
    roads.surface = surface
end
do
    local createStatic, makeVec3 = createObject, vec3
    local lamps, enabledWrites = {}, 0
    createObject = function(kind)
        if kind ~= "SpotLight" then return createStatic(kind) end
        local lamp = {
            fields = {},
            setField = function(self, name, _, value)
                self.fields[name] = value
                if name == "isEnabled" then enabledWrites = enabledWrites + 1 end
            end,
            setPosRot = function(self, x, y, z, qx, qy, qz)
                self.x, self.y, self.z = x, y, z
                self.qx, self.qy, self.qz = qx, qy, qz
            end,
            registerObject = function() end, delete = function() end,
        }
        lamps[#lamps + 1] = lamp
        return lamp
    end
    vec3 = function(x, y, z)
        local v = makeVec3(x, y, z)
        v.normalized = function(self) return self end
        return v
    end
    quatFromDir = function(direction) return direction end
    local isNight = true
    core_environment = { getLightState = function() return { isNight = isNight } end }
    local camera = vec3(0, 0, 3)
    render.setShell(7, 500, 0, 5, 1, 0)
    render.setShell(8, 115, 0, 5, 1, 0)
    render.setSettings({ ghostSpawnRadius = 340, ghostLampDist = 100, ghostLampScale = 25 })
    local before = allocated
    render.update(0, camera, "traffic.dae")
    assert(allocated == before + 1 and #lamps == 0, "the far shell and lights stay outside their radii")
    render.setSettings({ ghostSpawnRadius = 400, ghostLampDist = 120, ghostLampScale = 25 })
    render.update(0, camera, "traffic.dae")
    local fields = lamps[1].fields
    assert(allocated == before + 2 and tonumber(fields.brightness) == 0.7 and fields.isEnabled == "true")
    render.setSettings({ ghostSpawnRadius = 400, ghostLampDist = 50, ghostLampScale = 50 })
    render.update(0, camera, "traffic.dae")
    assert(tonumber(fields.brightness) == 1.4 and fields.isEnabled == "false", "existing lamps update and turn off")

    render.reset()
    lamps, enabledWrites = {}, 0
    render.setSettings({ ghostLampDist = 120, ghostLampScale = 50 })
    -- The tracked shell is visited before the untracked shell at the same distance.
    render.receive({ { 1, 800, 0, 0, 0, 1 } })
    render.setShell(1, 80, 0, 5, 0, -1)
    render.setShell(2, -80, 0, 5, 0, 1)
    for i = 1, 7 do render.setShell(i + 2, i * 10, 0, 5, 0, 1) end
    render.setShell(10, 90, 0, 5, 1, 0)
    render.setShell(11, 100, 0, 5, 1, 0)
    render.update(0, camera, "traffic.dae")
    assert(#lamps == 8 and enabledWrites == 8, "night creates and enables only the closest eight lamps")
    local selected = {}
    for _, lamp in ipairs(lamps) do
        assert(not selected[lamp.x] and lamp.z == 5.65 and tonumber(lamp.fields.brightness) == 1.4,
            "selected lamps retain their height and configured brightness")
        local hy = lamp.x == 80 and -1 or 1
        assert(lamp.y == hy * 2 and lamp.qx == 0 and lamp.qy == hy and lamp.qz == -0.05,
            "lamp offset and direction follow the selected shell")
        selected[lamp.x] = true
    end
    for i = 1, 8 do assert(selected[i * 10], "closest lamps include the first shell at the cutoff distance") end

    render.update(0.1, camera, "traffic.dae")
    assert(enabledWrites == 8, "active lamps stay enabled without repeated writes")
    isNight = false
    render.update(0.5, camera, "traffic.dae")
    assert(enabledWrites == 16, "daylight disables each active lamp once")
    for _, lamp in ipairs(lamps) do assert(lamp.fields.isEnabled == "false") end
    render.update(0.5, camera, "traffic.dae")
    render.update(0.1, camera, "traffic.dae")
    assert(enabledWrites == 16, "daylight frames do not repeat isEnabled writes")
    isNight = true
    render.update(0.5, camera, "traffic.dae")
    assert(#lamps == 8 and enabledWrites == 24, "night re-enables the existing lamps")
    render.reset()
    render.setSettings()
    createObject, vec3, quatFromDir, core_environment = createStatic, makeVec3, nil, nil
end

render.receive({ { 1, 0, 0, 90, 100, 0 } })
render.update(0.2)
render.receive({ { 1, 20, 0, 90, 100, 0 } })
render.update(0.55)
local delayedPose = render.getPose(1)
local extra = delayedPose.x - 2
assert(extra > 0 and extra < 0.35 * delayedPose.speed, "late snapshots damp extrapolation")
render.receive({ { 1, 400, 0, 90, 0, 0 } })
assert(render.getPose(1).x == 40, "teleports skip interpolation")
render.reset()

do
    local colors, neutral = {}, 0
    for id = 1, 10000 do
        local paint, idx = render.pickPaint(id)
        assert(paint == render.pickPaint(id), "palette depends only on ghost ID")
        colors[idx] = paint
        if idx <= 5 then neutral = neutral + 1 end
    end
    assert(#colors == 16 and neutral > 6800 and neutral < 7200, "all colors occur with neutral colors in the majority")

    render.receive({ { 1, 0, 0, 90, 100, 1 } })
    render.update(0.2)
    render.receive({ { 1, 20, 20, 0, 100, 1 } })
    render.update(0.1)
    local turn = render.getPose(1)
    assert(turn.x > 1.1 and turn.y < 0.9 and math.abs(turn.yaw - 45) < 1e-6,
        "heading tangents bend the path through the turn")
    render.update(0.1)
    local endpoint = render.getPose(1)
    assert(math.abs(endpoint.x - 2) < 1e-6 and math.abs(endpoint.y - 2) < 1e-6)

    render.receive({ { 1, 20, 21, 180, 0, 1 } })
    local lastY = endpoint.y
    for _ = 1, 20 do
        render.update(0.01)
        local stop = render.getPose(1)
        assert(math.abs(stop.x - 2) < 1e-6 and stop.y >= lastY and stop.y <= 2.1,
            "a short segment ending in a sharp turn and stop never reverses or overshoots")
        lastY = stop.y
    end
    render.update(0.5)
    assert(render.getPose(1).y == 2.1, "stopped ghost stays at the snapshot position")
    render.reset()
end

do
    local p = { x = 10, y = 12, yaw = 90, speed = 20, cfgIdx = 1 }
    render.showGhost(1, p, true)
    render.showGhost(2, p)
    render.update(0.05)
    local moving = render.getPose(1)
    assert(math.abs(moving.x - 11) < 1e-6 and moving.speed == p.speed and moving.cfgIdx == 1,
        "demotion extrapolates from the first frame with the original speed and configuration")
    assert(render.getPose(2).x == 10, "ordinary recovery still waits for the interpolation span")
    render.update(1)
    assert(math.abs(render.getPose(1).x - 15) < 1e-6, "demotion extrapolation fades and stops within its bound")
    render.reset()
end

render.receive({ { 1, 0, 0, 90, 0, 0 } })
render.update(0.4)
render.receive({ { 1, 100, 0, 90, 0, 0 } })
render.update(0.14)
assert(math.abs(render.getPose(1).x - 5) < 0.001, "a late packet lengthens the smoothed interpolation span")
render.reset()

do
    nodes = {
        a = { pos = vec3(-150, -10, 10), links = { b = { inNode = "a", oneWay = true } } },
        b = { pos = vec3(150, -10, 10) },
        c = { pos = vec3(-150, 10, 10), links = { d = { inNode = "c", oneWay = true } } },
        d = { pos = vec3(150, 10, 10) },
    }
    assert(roads.build())
    local candidates = roads.nearby(0, 0, 20)
    assert(#candidates == 2 and candidates[1].from == "a" and candidates[2].from == "c",
        "nearby returns each multi-cell edge once, in cell order")

    local first = candidates[1]
    local start = first.a
    local reads = 0
    first.a = setmetatable({}, { __index = function(_, key)
        if key == "x" then reads = reads + 1 end
        return start[key]
    end })
    local narrow = roads.closest(50, -10, 1, 0, 2)
    assert(narrow == first and reads > 0, "single-cell lookup evaluates the first edge")
    local singleCellReads = reads
    reads = 0
    local edge, distance, lane = roads.closest(0, 0, 1, 0, 20)
    first.a = start
    assert(edge == first and distance == 150 and lane == 1, "closest keeps the first equally scored edge")
    assert(reads == singleCellReads, "closest evaluates a multi-cell edge only once")

    nodes = { c = nodes.c, d = nodes.d }
    assert(roads.build())
    local replacement = roads.closest(0, 0, 1, 0, 20)
    assert(replacement and replacement.from == "c" and replacement ~= candidates[2],
        "rebuilding after a graph change discards old candidates")
    roads.reset()
    assert(not roads.closest(0, 0, 1, 0, 20) and #roads.nearby(0, 0, 20) == 0, "reset clears the road grid")
    assert(roads.build() and roads.closest(0, 0, 1, 0, 20), "lookups work after rebuilding the reset graph")
end

-- Roads width interpolation, reverse-lane minimum offset, roll profile, bridge guard, and ray budget.
nodes = {
    a = { pos = vec3(0, 0, 10), radius = 2, links = { b = { inNode = "a" } } },
    b = { pos = vec3(300, 0, 10), radius = 4 },
}
assert(roads.build())
local twoWay = roads.closest(0, 1, 1, 0, 10)
assert(twoWay and twoWay.rev and twoWay.rev.rev == twoWay, "two-way road links reverse edge")
local _, pyStart = roads.point(twoWay, 0, 1)
local _, pyMid = roads.point(twoWay, 150, 1)
local _, pyEnd = roads.point(twoWay, 300, 1)
assert(math.abs(pyStart - (-1.3)) < 1e-4, "narrow two-way start clamps lateral offset to +-1.3 m")
assert(math.abs(pyMid - (-1.5)) < 1e-4, "interpolates width linearly at midpoint")
assert(math.abs(pyEnd - (-2.0)) < 1e-4, "wide end uses full radius fraction")
local baseCast = castRayStatic
local budgetRays = 0
roads.beginFrame()
castRayStatic = function(origin)
    budgetRays = budgetRays + 1
    -- Banked road: lower y (right side for +X travel) is higher than upper y.
    local _, centerY = roads.point(twoWay, 8, 1)
    local surfaceZ = 10 + (centerY - origin.y) * 0.1
    return origin.z - surfaceZ
end
local pz, prl = roads.profile(twoWay, 10, 1)
assert(math.abs(pz - 10) < 0.05 and prl > 0.05, "profile returns ground z and positive bank roll")
-- Bridge overhead guard: overpass at z+3.5 must yield to road at z.
local bridgeHitCount = 0
roads.beginFrame()
castRayStatic = function(origin)
    bridgeHitCount = bridgeHitCount + 1
    if origin.z > 12 then return origin.z - 12.6 end
    return origin.z - 10.0
end
local roadZ = roads.surface(50, -1.5, 10)
assert(math.abs(roadZ - 10.0) < 0.01 and bridgeHitCount == 2, "bridge guard probes underneath overhead deck")
for _, height in ipairs({ 0.5, 0.7 }) do
    roads.beginFrame()
    castRayStatic = function(origin)
        local top = 10 + height
        return origin.z - (origin.z >= top and top or 10)
    end
    assert(math.abs(roads.surface(50, -1.5, 10) - 10) < 0.01, "low obstacle is not the road surface")
    roads.beginFrame()
    castRayStatic = function(origin, _, length)
        local depth = origin.z - (10 + height)
        return depth >= 0 and depth or length
    end
    assert(math.abs(roads.surface(50, -1.5, 10) - (10 + height)) < 0.01, "sole road surface above graph is retained")
end
-- Strict per-frame ray budget.
budgetRays = 0
roads.beginFrame()
castRayStatic = function() budgetRays = budgetRays + 1; return 3 end
for s = 0, 300, 4 do roads.profile(twoWay, s, 1) end
assert(budgetRays <= roads.RAYS_PER_FRAME and roads.getRayBudget() >= 0, "profile strictly enforces RAYS_PER_FRAME budget")
roads.beginFrame()
assert(roads.getRayBudget() == roads.RAYS_PER_FRAME, "beginFrame resets ray budget")

do
    local limit = 4000
    nodes = {
        a = { pos = vec3(0, 0, 10), radius = 4, links = { b = { inNode = "a", oneWay = true } } },
        b = { pos = vec3(3 * limit * roads.PSTEP, 0, 10), radius = 4 },
    }
    assert(roads.build())
    local edge = roads.closest(0, 0, 1, 0, 10)
    budgetRays = 0
    for i = 0, limit - 1 do
        roads.beginFrame()
        roads.profile(edge, i * roads.PSTEP, 1)
    end
    assert(budgetRays == 3 * limit, "each distinct profile fills one cache entry")
    roads.profile(edge, 0, 1)
    assert(budgetRays == 3 * limit, "profile remains cached at the limit")
    roads.profile(edge, limit * roads.PSTEP, 1)
    roads.profile(edge, limit * roads.PSTEP, 1)
    assert(budgetRays == 3 * (limit + 1), "overflow inserts and retains the latest profile")
    roads.profile(edge, roads.PSTEP, 1)
    assert(budgetRays == 3 * (limit + 1), "overflow retains the second-oldest profile")
    roads.profile(edge, 0, 1)
    assert(budgetRays == 3 * (limit + 2), "overflow evicts the earliest profile")
    roads.profile(edge, roads.PSTEP, 1)
    assert(budgetRays == 3 * (limit + 3), "the next insertion evicts the second-oldest profile")
    for i = limit + 1, 3 * limit do
        roads.beginFrame()
        roads.profile(edge, i * roads.PSTEP, 1)
    end
    assert(budgetRays == 3 * (3 * limit + 3), "insertion continues after the FIFO head wraps")
    roads.profile(edge, (2 * limit + 1) * roads.PSTEP, 1)
    assert(budgetRays == 3 * (3 * limit + 3), "the oldest of the last 4000 samples remains cached")
    roads.profile(edge, 2 * limit * roads.PSTEP, 1)
    assert(budgetRays == 3 * (3 * limit + 4), "the previous sample has been evicted after wrapping")
end

-- Render pitch/roll on sloped banked road in near (< 70 m) and mid (70-160 m) zones.
nodes = {
    a = { pos = vec3(-20, 0, 3), radius = 4, links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(120, 0, 17), radius = 4 },
}
assert(roads.build())
local function slopedSurface(x, y)
    -- +10% uphill along +X and +8% bank (right side -Y higher).
    return 5 + x * 0.1 - y * 0.08
end
castRayStatic = function(origin)
    return origin.z - slopedSurface(origin.x, origin.y)
end
render.reset()
render.receive({ { 1, 0, 0, 90, 100, 0 } })
render.update(0.1, vec3(0, 10, 5), "traffic.dae")
local colR, colF, colU = lastTransform[0], lastTransform[1], lastTransform[2]
assert(colF.z > 0.08, "near-zone transform pitches nose uphill (forward.z > 0)")
assert(colR.z > 0.05 and math.abs(colU.x) > 0.04, "near-zone transform rolls with road bank")
local dotRF = colR.x * colF.x + colR.y * colF.y + colR.z * colF.z
local dotFU = colF.x * colU.x + colF.y * colU.y + colF.z * colU.z
local lenU = math.sqrt(colU.x ^ 2 + colU.y ^ 2 + colU.z ^ 2)
assert(math.abs(dotRF) < 1e-4 and math.abs(dotFU) < 1e-4 and math.abs(lenU - 1) < 1e-4, "transform basis stays orthonormal")
render.receive({ { 1, 0, 0, 90, 100, 0 } })
render.setShell(1, 0, 0, 5, 1, 0)
render.update(0, vec3(0, 10, 5), "traffic.dae")
assert(math.abs(lastTransform[1].z - colF.z) < 1e-6 and math.abs(lastTransform[0].z - colR.z) < 1e-6,
    "shell keeps the previous ghost pitch and roll across snapshots")
render.setShell(1)
-- Mid zone (100 m away) uses 3-ray roads.profile (z, roll) + edge slope pitch.
render.receive({ { 2, 0, 0, 90, 100, 0 } })
render.update(0.1, vec3(0, 100, 5), "traffic.dae")
assert(lastTransform[1].z > 0.08 and lastTransform[0].z > 0.05, "mid-zone transform keeps pitch and roll from profile")
render.reset()
castRayStatic = baseCast

do
    local previousBe = be
    local probes = 0
    be = { getSurfaceHeightBelow = function(_, point)
        probes = probes + 1
        return slopedSurface(point.x, point.y)
    end }
    local camera = vec3(0, 10, 5)
    local function draw(dt)
        roads.beginFrame()
        render.update(dt or 0.1, camera, "traffic.dae")
    end
    local function snapshot(x, yaw)
        render.receive({ { 2, x * 10, 0, yaw, 0, 0 } })
    end
    snapshot(0, 90)
    draw()
    local z, pitch, roll = position.z, lastTransform[1].z, lastTransform[0].z
    assert(probes == 4, "first near pose measures all four corners")
    snapshot(0, 90)
    draw()
    assert(probes == 4, "stationary ghost reuses the near pose across snapshots on either half-frame")
    snapshot(2, 90)
    draw()
    assert(position.x > 0.5 and position.x < 3 and probes == 4, "moving ghost skips rays on its rayHalf frame")
    assert(position.z == z and lastTransform[1].z == pitch and lastTransform[0].z == roll,
        "rayHalf retains the sampled height, pitch, and roll")
    draw()
    assert(probes == 8 and position.z > z + 0.1, "next frame resamples at the new position")
    snapshot(2, 120)
    draw(0.2)
    assert(probes == 12, "a sharp turn resamples even on rayHalf")
    draw()
    snapshot(6, 120)
    draw(0.2)
    assert(probes == 16, "moving at least three meters resamples even on rayHalf")
    render.reset()
    snapshot(6, 120)
    roads.beginFrame()
    while roads.getRayBudget() >= 8 do roads.surface(0, 0, 5) end
    probes = 0
    render.update(0.1, camera, "traffic.dae")
    assert(probes <= 3, "low budget falls back to the road profile")
    local fallbackProbes = probes
    draw()
    assert(probes == fallbackProbes + 4, "budget fallback leaves the near sample empty for the next frame")
    render.reset()

    local heading = 1
    getCameraForward = function() return vec3(heading, 0, 0) end
    camera = vec3(-50, 0, 5)
    snapshot(0, 90)
    draw()
    local cachedZ, cachedPitch = position.z, lastTransform[1].z
    local cachedProbes, before = probes, transformed
    heading = -1
    render.receive({ { 2, 0, 0, 90, 100, 0 } })
    draw(0.25)
    local behindX = position.x
    assert(transformed == before + 1 and behindX > 0 and probes == cachedProbes
        and math.abs(position.z - cachedZ - behindX * 0.1) < 1e-6
        and lastTransform[1].z == cachedPitch, "behind-camera motion uses cached height, grade and pitch without rays")
    draw(0.05)
    local handoffX = render.getHandoffPose(2)
    assert(transformed == before + 1 and probes == cachedProbes and handoffX == behindX,
        "the staggered frame keeps the visible pose available for handoff without raycasts")
    draw(0.05)
    assert(transformed == before + 2 and probes == cachedProbes and position.x > behindX,
        "behind-camera motion resumes on the next frame without rays")

    getCameraForward = nil
    be.getSurfaceHeightBelow = function() return 9 end
    camera = vec3(40, 10, 9)
    snapshot(40, 90)
    draw(0.01)
    assert(position.x == 40 and position.z == 9 and math.abs(lastTransform[1].z) < 1e-6
        and math.abs(lastTransform[0].z) < 1e-6, "a teleport clears the previous surface height, pitch and roll")
    render.reset()
    be = previousBe
end

do
    local closest, point, surface = roads.closest, roads.point, roads.surface
    local camera = vec3(0, 10, 5)
    for _, switchEdge in ipairs({ true, false }) do
        local firstEdge = { dx = 1, dy = 0, dz = 0, length = 10 }
        local nextEdge = switchEdge and { dx = 1, dy = 0, dz = 0, length = 10 } or firstEdge
        local height, samples = 5, 0
        roads.closest = function(x) return x < 0.5 and firstEdge or nextEdge, x, 1 end
        roads.point = function() return 0, 0, height end
        roads.surface = function()
            samples = samples + 1
            return height
        end
        roads.beginFrame()
        render.receive({ { 1, 0, 0, 90, 0, 0 } })
        render.update(0.2, camera, "traffic.dae")
        assert(samples == 4 and position.z == 5, "the initial near pose is sampled")
        height = switchEdge and 5.75 or 7
        render.receive({ { 1, 10, 0, 90, 0, 0 } })
        render.update(0.2, camera, "traffic.dae")
        assert(samples == 8 and position.z == height, switchEdge
            and "a new edge invalidates near height even on rayHalf"
            or "an edge height gap above 1.5 m invalidates near height even on rayHalf")
        render.reset()
    end
    roads.closest, roads.point, roads.surface = closest, point, surface
end

-- Smooth Bezier corner trajectory and bendV2 deceleration in ghostTrafficSim.
nodes = {
    a = { pos = vec3(-50, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(0, 0, 3), links = { c = { inNode = "b", oneWay = true } } },
    c = { pos = vec3(0, 50, 3) },
}
assert(roads.build())
sim.reset()
sim.restore({ { 1, -200, 0, 90, 140, 0 } })
local sawMidYaw, sawInsideArc, minTurnSpeed = false, false, math.huge
for _ = 1, 60 do
    sim.advance(0.1)
    local row = states()[1]
    assert(row)
    local x, y, yaw, spd = row[2] / 10, row[3] / 10, row[4], row[5] / 10
    if yaw > 15 and yaw < 75 then sawMidYaw = true end
    if x > -4 and x < -0.5 and y > 0.5 and y < 4 then sawInsideArc = true end
    if x > -8 and y < 8 then minTurnSpeed = math.min(minTurnSpeed, spd) end
end
assert(sawMidYaw, "Bezier junction emits smooth intermediate yaw angles")
assert(sawInsideArc, "Bezier junction curves inside the 90-degree corner")
assert(minTurnSpeed < 10, "bendV2 decelerates before a sharp corner")

-- Deterministic per-id driver variety.
nodes = {
    a = { pos = vec3(0, 0, 3), links = { b = { inNode = "a", oneWay = true, speedLimit = 20 } } },
    b = { pos = vec3(200, 0, 3) },
    c = { pos = vec3(0, 20, 3), links = { d = { inNode = "c", oneWay = true, speedLimit = 20 } } },
    d = { pos = vec3(200, 20, 3) },
}
assert(roads.build())
sim.reset()
sim.restore({ { 1, 0, 0, 90, 100, 0 }, { 2, 0, 200, 90, 100, 0 } })
for _ = 1, 40 do sim.advance(0.15) end
cars = states()
assert(cars[1][5] ~= cars[2][5], "different ghost IDs drive with distinct deterministic speeds")
local function speedWithAggression(aggression)
    sim.reset()
    sim.setSettings({ ghostAggression = aggression })
    sim.restore({ { 1, 0, 0, 90, 100, 0 } })
    for _ = 1, 40 do sim.advance(0.15) end
    return states()[1][5]
end
assert(speedWithAggression(0.30) == speedWithAggression(nil))
assert(speedWithAggression(1) > speedWithAggression(0.30))
sim.setSettings()

do
    local slow, fast = math.huge, 0
    for id = 1, 20 do
        sim.restore({ { id, 0, 0, 90, 200, 1 } })
        for _ = 1, 75 do sim.advance(0.1) end
        local speed = states()[id][5] / 10
        slow, fast = math.min(slow, speed), math.max(fast, speed)
    end
    assert(slow >= 16 and slow < 17 and fast > 23 and fast <= 24,
        ("drivers on a 20 m/s road reach both ends of the wider speed profile (%.1f, %.1f)"):format(slow, fast))
end

do
    nodes = {
        a = { pos = vec3(0, 0, 3), radius = 2.6, links = { b = { inNode = "a" } } },
        b = { pos = vec3(200, 0, 3), radius = 2.6 },
        c = { pos = vec3(0, 20, 3), radius = 0.10, links = { d = { inNode = "c", oneWay = true } } },
        d = { pos = vec3(200, 20, 3), radius = 0.10 },
    }
    assert(roads.build())
    local function lateral(id, y)
        sim.restore({ { id, 0, y * 10, 90, 100, 1 } })
        for _ = 1, 55 do sim.advance(0.1) end
        local _, py = sim.pose(id)
        return y - py
    end
    local outward, inward = lateral(8, -1.3), lateral(2, -1.3)
    assert(outward > 0.1 and outward <= 0.18 and outward == lateral(8, -1.3),
        "an ID has a repeatable offset within 18 cm")
    assert(inward == 0, "an inward offset cannot enter the oncoming margin")
    local narrow = lateral(8, 20)
    assert(narrow > 0.08 and narrow <= 0.100001, "the offset fits a very narrow lane")
end

do
    nodes = {
        a = { pos = vec3(-40, 0, 3), links = { j = { inNode = "a", speedLimit = 22 } } },
        j = { pos = vec3(0, 0, 3), links = {
            b = { inNode = "j", oneWay = true, speedLimit = 22 },
            c = { inNode = "j", oneWay = true, speedLimit = 6 },
        } },
        b = { pos = vec3(300, 0, 3) },
        c = { pos = vec3(300, 80, 3) },
    }
    assert(roads.build())
    math.randomseed(222)
    local arterial = 0
    for _ = 1, 100 do
        sim.restore({ { 1, -150, -18, 90, 160, 1 } })
        for _ = 1, 75 do sim.advance(0.1) end
        local x, y = sim.pose(1)
        assert(x > 25, "the route leaves the junction without taking the reverse edge")
        if y < 2 then arterial = arterial + 1 end
    end
    assert(arterial >= 70 and arterial < 100, "traffic favors the arterial but sometimes takes the side road")
    sim.restore({ { 1, -250, 18, 270, 100, 1 } })
    for _ = 1, 45 do sim.advance(0.1) end
    assert(sim.pose(1) < -39 and states()[1][4] == 270 and states()[1][5] == 0,
        "the reverse edge is excluded even when it is the only exit")
end

-- STOP sign (action = 3) pauses briefly then releases; stuck ghosts auto-remove after 45 s outside red light.
nodes = {
    a = { pos = vec3(-40, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(40, 0, 3) },
}
assert(roads.build())
sim.reset()
sim.setSignals({ a = { b = { { action = 3, pos = vec3(-5, 0, 3) } } } })
sim.restore({ { 1, -180, 0, 90, 100, 0 } })
local waitTicks = 0
for _ = 1, 45 do
    sim.advance(0.15)
    local row = states()[1]
    if row and row[5] <= 3 and row[2] < -40 then waitTicks = waitTicks + 1 end
end
assert(waitTicks >= 8, "ghost holds at STOP sign (action = 3) for at least 1.2 s")
for _ = 1, 30 do sim.advance(0.15) end
cars = states()
assert(cars[1] and cars[1][2] > -20 and cars[1][5] > 0, "ghost proceeds past STOP sign after wait")

do
    local sign = { action = 3, pos = vec3(-5, 0, 3) }
    sim.setSignals({ a = { b = { sign } } })
    sim.restore({ { 1, -165, 0, 90, 0, 0 } })
    sim.setObstacles({ { x = -9, y = 0 } })
    for _ = 1, 20 do sim.advance(0.15) end
    -- Move the stop line to the stationary ghost after it has spent time eight metres back.
    sign.pos = vec3(-13, 0, 3)
    sim.setObstacles({})
    for _ = 1, 6 do sim.advance(0.15) end
    assert(states()[1][2] == -165, "time spent in a queue eight metres back does not count at the stop line")

    sign.pos = vec3(-5, 0, 3)
    sim.setObstacles({ { x = -9, y = 0 } })
    sim.advance(0.15)
    assert(states()[1][2] == -165, "the car stays still while the stop line is out of range")
    sign.pos = vec3(-13, 0, 3)
    sim.setObstacles({})
    for _ = 1, 8 do sim.advance(0.15) end
    assert(states()[1][2] == -165, "an interrupted hold must restart the full STOP wait")
    for _ = 1, 5 do sim.advance(0.15) end
    assert(states()[1][2] > -165, "the car releases after the continuous STOP wait")
end

-- Red light does not trigger stuck auto-removal; dead-end/stuck outside red light removes after > 45 s.
sim.reset()
sim.setSignals({ a = { b = { { action = 2, pos = vec3(-5, 0, 3) } } } })
sim.setFoci({ { 1, 200, 0 } })
local queue = { { 1, -85, 0, 90, 0, 0 }, { 2, -150, 0, 90, 0, 0 }, { 3, -215, 0, 90, 0, 0 } }
sim.restore(queue)
for _ = 1, 320 do sim.advance(0.15) end
assert(#sim.snapshot() == 3 and states()[3][5] == 0, "a red-light queue survives a long stop outside KEEP")
sim.setSignals(nil)
sim.setObstacles({ { x = -1, y = 0 } })
sim.restore(queue)
for _ = 1, 320 do sim.advance(0.15) end
assert(#sim.snapshot() == 3 and states()[3][5] == 0, "a queue behind a real car survives a long stop outside KEEP")
sim.setObstacles({})

-- BeamNG's core_trafficSignals returns sd.pos as a vec3 (LuaJIT cdata), not a table.
do
    local ffi = require("ffi")
    ffi.cdef("typedef struct { double x, y, z; } bj_signal_vec3;")
    local function cdataPos(x, y, z) return ffi.new("bj_signal_vec3", x, y, z) end
    assert(type(cdataPos(0, 0, 0)) == "cdata", "fixture position is real cdata")
    local malformedPos = ffi.new("int[2]")
    sim.setSignals({ a = { b = { { action = 3, pos = malformedPos } } } })
    sim.advance(0.15)
    sim.setSignals(nil)
    nodes = {
        a = { pos = vec3(-40, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
        b = { pos = vec3(40, 0, 3) },
    }
    assert(roads.build())

    sim.reset()
    sim.setSignals({ a = { b = { { action = 3, pos = cdataPos(-5, 0, 3) } } } })
    sim.restore({ { 1, -180, 0, 90, 100, 0 } })
    local held = 0
    for _ = 1, 45 do
        sim.advance(0.15)
        local row = states()[1]
        if row and row[5] <= 3 and row[2] < -40 then held = held + 1 end
    end
    assert(held >= 8, "cdata sd.pos: ghost holds at STOP sign (action = 3)")

    sim.reset()
    sim.setSignals({ a = { b = { { action = 2, pos = cdataPos(-5, 0, 3) } } } })
    sim.restore({ { 1, -250, 0, 90, 120, 0 } })
    for _ = 1, 50 do sim.advance(0.15) end
    cars = states()
    assert(cars[1] and cars[1][5] == 0 and cars[1][2] <= -80,
        "cdata sd.pos: ghost stops at a red traffic signal")

    nodes = {
        a = nodes.a,
        b = nodes.b,
        c = { pos = vec3(-40, 100, 3), links = { d = { inNode = "c", oneWay = true } } },
        d = { pos = vec3(200, 100, 3) },
    }
    assert(roads.build())
    local start = { { 1, -180, 0, 90, 100, 1 }, { 2, -180, 1000, 90, 100, 1 } }
    for _, action in ipairs({ 2, 3 }) do
        local list = {
            { action = action, pos = malformedPos },
            { action = action, pos = cdataPos(-5, 0, 3) },
        }
        local row = setmetatable({}, { __index = { b = list } })
        local failedLookups = 0
        local mapSignals = setmetatable({}, { __index = function(_, from)
            if from == "a" then return row end
            failedLookups = failedLookups + 1
            error("fixture: signal lookup unavailable")
        end })
        local trajectory = {}
        sim.setSignals(mapSignals)
        sim.restore(start)
        for tick = 1, 75 do
            sim.advance(0.15)
            trajectory[tick] = {
                rows = states(),
                { sim.pose(1) },
                { sim.pose(2) },
            }
        end

        sim.restore(start)
        failedLookups = 0
        local held, released = 0, false
        for tick, expected in ipairs(trajectory) do
            local slices = tick % 2 == 0 and 3 or 4
            for slice = 1, slices do sim.advanceStep(0.15, slice, slices) end
            local actual = states()
            for id = 1, #start do
                for i, value in ipairs({ sim.pose(id) }) do
                    assert(value == expected[id][i], "atomic and sliced steps keep the same pose over multiple cycles")
                end
                assert(actual[id][5] == expected.rows[id][5], "atomic and sliced steps keep the same speed")
            end
            local x, speed = actual[1][2], actual[1][5]
            if speed <= 3 and x <= -80 then held = held + 1 end
            if held >= 8 and x > -20 and speed > 0 then released = true end
        end
        assert(failedLookups > 0 and sim.pose(2) > 50, "a failed signal lookup leaves the other ghost moving")
        local stopped = states()[1]
        if action == 2 then
            assert(stopped[5] == 0 and stopped[2] <= -80, "sliced steps hold the ghost at a red signal")
        else
            assert(held >= 8, "sliced steps hold the ghost at a STOP sign")
            assert(released, "sliced steps release the ghost after a STOP sign")
        end
    end
    sim.setSignals(nil)
end
sim.restore({ { 1, 399, 0, 90, 0, 0 } })
sim.setFoci({ { 1, 40, 0 } })
for _ = 1, 320 do sim.advance(0.15) end
assert(states()[1] ~= nil, "a stuck ghost stays visible near a focus")
sim.setFoci({ { 1, 200, 0 } })
sim.advance(0.15)
assert(states()[1] == nil, "after 45 s a stuck ghost outside KEEP is removed")
sim.setFoci({})

do
    nodes = {
        a = { pos = vec3(-50, -2, 3), links = { b = { inNode = "a", oneWay = true } } },
        b = { pos = vec3(50, -2, 3) },
        c = { pos = vec3(2, -50, 3), links = { d = { inNode = "c", oneWay = true } } },
        d = { pos = vec3(2, 50, 3) },
        e = { pos = vec3(50, 2, 3), links = { f = { inNode = "e", oneWay = true } } },
        f = { pos = vec3(-50, 2, 3) },
        g = { pos = vec3(-2, 50, 3), links = { h = { inNode = "g", oneWay = true } } },
        h = { pos = vec3(-2, -50, 3) },
    }
    assert(roads.build())
    sim.restore({ { 1, -40, -20, 90, 0, 0 }, { 2, 20, -40, 0, 0, 0 },
        { 3, 40, 20, 270, 0, 0 }, { 4, -20, 40, 180, 0, 0 } })
    for _ = 1, 65 do sim.advance(0.15) end
    for _, row in ipairs(sim.snapshot()) do assert(row[5] == 0, "the four ghosts mutually yield before the timeout") end
    local released = 0
    for _ = 1, 13 do
        sim.advance(0.15)
        released = 0
        for _, row in ipairs(sim.snapshot()) do
            if row[5] > 0 then released = released + 1 end
        end
        if released > 0 then break end
    end
    assert(released == 1, "the yield timeout releases only one ghost from a four-car deadlock")
    for _ = 1, 70 do sim.advance(0.15) end
    cars = states()
    assert(cars[1][2] > 40 and cars[2][3] > 40 and cars[3][2] < -40 and cars[4][3] < -40,
        "all four ghosts eventually clear after the temporary release")
end

-- Exact centerline C1 derivative |dB_center/ds| == 1 on ++ -> + (90 deg) and short 0.6 m edge (+ -> ++).
local function yawDelta(a, b)
    local d = (b - a + 180) % 360 - 180
    return math.abs(d)
end
local function assertC1At(startX, startY, startYaw, startSpeed, label)
    local eps = 1e-5
    local dt = eps / (startSpeed / 10)
    local x0, y0 = sim.pose(1)
    assert(x0 and y0)
    sim.advance(dt)
    local x1, y1 = sim.pose(1)
    local actualDs = math.sqrt((x1 - x0) ^ 2 + (y1 - y0) ^ 2)
    local ratio = actualDs / eps
    assert(math.abs(ratio - 1) < 0.01, label .. " |dB/ds| ~= 1 (got " .. tostring(ratio) .. ")")
end
nodes = {
    a = { pos = vec3(-50, 0, 3), radius = 4, links = { b = { inNode = "a", oneWay = true, lanes = "++" } } },
    b = { pos = vec3(0, 0, 3), radius = 4, links = { c = { inNode = "b", oneWay = true, lanes = "+" } } },
    c = { pos = vec3(0, 50, 3), radius = 4 },
}
assert(roads.build())
sim.reset()
-- Centerline (lat = 0) at entry (x = -6.0) of d = 6.0 turn keeps |dB_center/ds| == 1.000 identically.
sim.restore({ { 1, -60, 0, 90, 100, 0 } })
assertC1At(-6.0, 0.0, 90, 100, "++->+ centerline at entry")
-- Full run across ++ -> + transition from inner lane (y = +2.0, lat = -2.0).
sim.restore({ { 1, -100, 20, 90, 100, 0 } })
local prevRow = states()[1]
local maxPosStep, maxYawStep = 0, 0
for _ = 1, 250 do
    sim.advance(0.01)
    local row = states()[1]
    assert(row)
    local dx, dy = (row[2] - prevRow[2]) / 10, (row[3] - prevRow[3]) / 10
    maxPosStep = math.max(maxPosStep, math.sqrt(dx * dx + dy * dy))
    maxYawStep = math.max(maxYawStep, yawDelta(prevRow[4], row[4]))
    prevRow = row
end
assert(maxPosStep < 0.5 and maxYawStep < 6, "Bezier ++ -> + transition stays continuous without position/yaw jumps")

nodes = {
    a = { pos = vec3(-30, 0, 3), radius = 4, links = { b = { inNode = "a", oneWay = true, lanes = "+" } } },
    b = { pos = vec3(0, 0, 3), radius = 4, links = { c = { inNode = "b", oneWay = true, lanes = "++" } } },
    c = { pos = vec3(0, 0.6, 3), radius = 4, links = { d = { inNode = "c", oneWay = true, lanes = "++" } } },
    d = { pos = vec3(0, 30, 3), radius = 4 },
}
assert(roads.build())
sim.reset()
-- For 0.6 m next edge, blendDist = 0.27 m, so entry starts at s = 29.73 (x = -0.27).
sim.restore({ { 1, -3, 0, 90, 100, 0 } })
local eps = 1e-5
local checkedShortBefore, checkedShortAfter = false, false
for _ = 1, 600 do
    local px, py = sim.pose(1)
    local sp = states()[1][5] / 10
    if not checkedShortBefore and px >= -0.2702 and px < -0.27001 then
        sim.advance(eps / sp)
        local qx, qy = sim.pose(1)
        local ratio = math.sqrt((qx - px) ^ 2 + (qy - py) ^ 2) / eps
        assert(math.abs(ratio - 1) < 0.01, "short 0.6 m edge before entry |dB/ds| ~= 1 (got " .. tostring(ratio) .. ")")
        checkedShortBefore = true
    elseif checkedShortBefore and not checkedShortAfter and px >= -0.27 and px <= -0.26995 then
        sim.advance(eps / sp)
        local qx, qy = sim.pose(1)
        local ratio = math.sqrt((qx - px) ^ 2 + (qy - py) ^ 2) / eps
        assert(math.abs(ratio - 1) < 0.01, "short 0.6 m edge after entry |dB/ds| ~= 1 (got " .. tostring(ratio) .. ")")
        checkedShortAfter = true
        break
    end
    sim.advance((px < -0.2705) and 0.0005 or 0.000005)
end
assert(checkedShortBefore and checkedShortAfter, "short 0.6 m edge C1 entry check completed on both sides")
-- Full traversal on the 0.6 m short edge (+ -> ++ 90 deg, start (-5, 0), speed 8 m/s, dt = 0.01).
sim.reset()
sim.restore({ { 1, -50, 0, 90, 80, 0 } })
prevRow = states()[1]
maxPosStep, maxYawStep = 0, 0
local sawExitEdge, maxLatStep = false, 0
local prevX = sim.pose(1)
local midShiftRow = nil
for _ = 1, 500 do
    sim.advance(0.01)
    local row = states()[1]
    assert(row)
    local cx, cy = sim.pose(1)
    local dx, dy = (row[2] - prevRow[2]) / 10, (row[3] - prevRow[3]) / 10
    maxPosStep = math.max(maxPosStep, math.sqrt(dx * dx + dy * dy))
    maxYawStep = math.max(maxYawStep, yawDelta(prevRow[4], row[4]))
    if cy > 1.0 then
        sawExitEdge = true
        maxLatStep = math.max(maxLatStep, math.abs(cx - prevX))
    end
    if not midShiftRow and cy >= 4.5 and cx > 0.25 and cx < 0.8 then
        midShiftRow = { row[1], row[2], row[3], row[4], row[5], row[6] }
    end
    prevX = cx
    prevRow = row
end
assert(sawExitEdge, "full traversal reaches straight 2-lane exit edge past 0.6 m corner")
assert(maxPosStep < 0.5 and maxYawStep <= 30,
    "short 0.6 m edge (+ -> ++) completes smoothly (maxYawStep=" .. tostring(maxYawStep) .. ")")
local exitX = sim.pose(1)
assert(exitX > 1.0 and maxLatStep < 0.05,
    "lateral offset smoothly converges to 2-lane target lane without snapping (exitX=" .. tostring(exitX) .. ", maxLatStep=" .. tostring(maxLatStep) .. ")")

-- restore() and pause -> resume() preserve actual lateral offset during mid-lane-shift (no 1.6 m snap to x = 2.0).
assert(midShiftRow, "captured mid-lane-shift snapshot row")
local expectedX = midShiftRow[2] / 10
sim.restore({ midShiftRow })
local restoredX = sim.pose(1)
assert(math.abs(restoredX - expectedX) < 0.15,
    "restore() preserves mid-shift lateral offset without snapping to lane center (got " .. tostring(restoredX) .. ", want ~" .. tostring(expectedX) .. ")")
for _ = 1, 300 do sim.advance(0.01) end
local afterRestoreX = sim.pose(1)
assert(afterRestoreX > restoredX + 0.5, "ghost smoothly converges toward target lane after restore()")

sim.restore({ midShiftRow })
sim.pause(1)
sim.resume(1, midShiftRow[2], midShiftRow[3], midShiftRow[4], midShiftRow[5])
local resumedX = sim.pose(1)
assert(math.abs(resumedX - expectedX) < 0.15,
    "resume() preserves mid-shift lateral offset without snapping to lane center (got " .. tostring(resumedX) .. ", want ~" .. tostring(expectedX) .. ")")
for _ = 1, 300 do sim.advance(0.01) end
local afterResumeX = sim.pose(1)
assert(afterResumeX > resumedX + 0.5, "ghost smoothly converges toward target lane after resume()")

-- Inner-lane 0.6 m short-edge traversal (++ approach starting at (-5, +2), lat = -2 m) into BOTH + and ++ exits.
for _, exitLanes in ipairs({ "+", "++" }) do
    nodes = {
        a = { pos = vec3(-30, 0, 3), radius = 4, links = { b = { inNode = "a", oneWay = true, lanes = "++" } } },
        b = { pos = vec3(0, 0, 3), radius = 4, links = { c = { inNode = "b", oneWay = true, lanes = exitLanes } } },
        c = { pos = vec3(0, 0.6, 3), radius = 4, links = { d = { inNode = "c", oneWay = true, lanes = exitLanes } } },
        d = { pos = vec3(0, 30, 3), radius = 4 },
    }
    assert(roads.build())
    sim.reset()
    sim.restore({ { 1, -50, 20, 90, 80, 0 } })
    local pRow = states()[1]
    local innerMaxYaw = 0
    for _ = 1, 400 do
        sim.advance(0.01)
        local row = states()[1]
        assert(row)
        innerMaxYaw = math.max(innerMaxYaw, yawDelta(pRow[4], row[4]))
        assert(row[4] >= 0 and row[4] <= 90 and row[4] <= pRow[4],
            "inner-lane 0.6 m turn (++ -> " .. exitLanes .. ") rotates yaw monotonically from 90 to 0 (prev=" .. tostring(pRow[4]) .. ", cur=" .. tostring(row[4]) .. ")")
        pRow = row
    end
    assert(innerMaxYaw <= 30,
        "inner-lane 0.6 m turn (++ -> " .. exitLanes .. ") avoids 211 deg yaw flip (maxYaw=" .. tostring(innerMaxYaw) .. ")")
end

-- fill() validates spawn ring against published Bezier pose (focus at (0, 140.1)).
nodes = {
    a = { pos = vec3(-50, 0, 3), radius = 3, links = { b = { inNode = "a", oneWay = true, lanes = "+" } } },
    b = { pos = vec3(0, 0, 3), radius = 3, links = { c = { inNode = "b", oneWay = true, lanes = "+" } } },
    c = { pos = vec3(0, 50, 3), radius = 3 },
}
assert(roads.build())
sim.reset()
sim.setFoci({ { 1, 0, 140.1 } })
math.randomseed(42)
for _ = 1, 40 do sim.fill(20) end
for _, row in ipairs(sim.snapshot()) do
    local d = math.sqrt((row[2] / 10) ^ 2 + (row[3] / 10 - 140.1) ^ 2)
    assert(d >= 140 and d <= 340, "spawned Bezier pose sits strictly inside [140, 340] m")
end

-- Repeated passes over the same STOP sign (action = 3) re-arm and wait both times.
nodes = {
    a = { pos = vec3(0, 0, 3), radius = 4, links = { b = { inNode = "a", oneWay = true, lanes = "+" } } },
    b = { pos = vec3(100, 0, 3), radius = 4, links = { c = { inNode = "b", oneWay = true, lanes = "+" } } },
    c = { pos = vec3(100, 100, 3), radius = 4, links = { d = { inNode = "c", oneWay = true, lanes = "+" } } },
    d = { pos = vec3(0, 100, 3), radius = 4, links = { a = { inNode = "d", oneWay = true, lanes = "+" } } },
}
assert(roads.build())
sim.reset()
sim.setSignals({ a = { b = { { action = 3, pos = vec3(50, 0, 3) } } } })
sim.restore({ { 1, 200, 0, 90, 100, 0 } })
local passStops = { 0, 0 }
local passIndex, onApproach = 1, true
for _ = 1, 600 do
    sim.advance(0.1)
    local row = states()[1]
    assert(row)
    local x, y, spd = row[2] / 10, row[3] / 10, row[5] / 10
    local inApproach = y < 15 and x >= 15 and x <= 50
    if inApproach then
        if not onApproach then
            passIndex = passIndex + 1
            onApproach = true
        end
        if passIndex <= 2 and spd <= 0.3 then
            passStops[passIndex] = passStops[passIndex] + 1
        end
    elseif y > 25 then
        onApproach = false
    end
    if passIndex >= 2 and y > 25 then break end
end
assert(passStops[1] >= 10 and passStops[2] >= 10, "STOP sign re-arms and stops the ghost on repeated passes")

-- Short loop where the same STOP sign stays inside the lookahead horizon.
nodes = {
    a = { pos = vec3(0, 0, 3), radius = 4, links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(20, 0, 3), radius = 4, links = { c = { inNode = "b", oneWay = true } } },
    c = { pos = vec3(20, 7, 3), radius = 4, links = { d = { inNode = "c", oneWay = true } } },
    d = { pos = vec3(0, 7, 3), radius = 4, links = { a = { inNode = "d", oneWay = true } } },
}
assert(roads.build())
sim.reset()
sim.setSignals({ a = { b = { { action = 3, pos = vec3(11, 0, 3) } } } })
sim.restore({ { 1, 10, 0, 90, 80, 0 } })
local shortStops = { 0, 0, 0 }
local shortPass, inForward = 1, true
for _ = 1, 600 do
    sim.advance(0.1)
    local row = states()[1]
    assert(row)
    local x, yaw, spd = row[2] / 10, row[4], row[5] / 10
    local forwardLeg = yaw > 45 and yaw < 135
    if forwardLeg then
        if not inForward then
            shortPass = shortPass + 1
            inForward = true
        end
        if shortPass <= 3 and x >= 3 and x <= 10 and spd <= 0.3 then
            shortStops[shortPass] = shortStops[shortPass] + 1
        end
    else
        inForward = false
    end
    if shortPass >= 3 and not forwardLeg then break end
end
assert(shortStops[1] >= 10 and shortStops[2] >= 10 and shortStops[3] >= 10,
    "STOP sign on the short loop stops on passes 1, 2, and 3")

-- Shared 160 rays/frame budget across pre-render profile calls and render.update() (saturates budget!).
nodes = {
    a = { pos = vec3(-20, 0, 3), radius = 4, links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(200, 0, 3), radius = 4 },
}
assert(roads.build())
render.reset()
local sharedRays = 0
local origCast = castRayStatic
castRayStatic = function()
    sharedRays = sharedRays + 1
    return 3
end
roads.beginFrame()
local preEdge = roads.closest(0, 0, 1, 0, 10)
roads.profile(preEdge, 0, 1)
assert(sharedRays == 3, "pre-render profile consumes 3 rays from shared budget")
-- Spend another 12 rays before drawing to distinguish a shared budget from a renderer reset.
for _ = 1, 12 do roads.surface(0, 0, 3) end
assert(sharedRays == 15)
-- Place 45 distinct cars strictly inside 70 m so rendering saturates the shared budget.
local crowd = {}
for i = 1, 45 do crowd[i] = { i, math.floor((i - 1) * 1.1 * 10 + 0.5), 0, 90, 0, 0 } end
render.receive(crowd)
render.update(0.1, vec3(25, 0, 3), "traffic.dae")
assert(sharedRays >= 153 and sharedRays <= 160 and sharedRays + roads.getRayBudget() == 160,
    "renderer shares the frame budget and leaves room for double probes at each corner")
render.reset()

-- Incomplete bank roll sample (3 rays left, bridge check consumes 2 for zm) must NOT be cached.
local bankEdge = roads.closest(80, 0, 1, 0, 10)
roads.beginFrame()
castRayStatic = function() return 3 end
while roads.getRayBudget() > 3 do roads.surface(50, 0, 3) end
assert(roads.getRayBudget() == 3)
castRayStatic = function(origin)
    -- Plane with +0.10 roll (right side -Y higher) and elevation > zg + 0.8 to trigger bridge probe.
    local z = 4.2 - origin.y * 0.10
    return origin.z - z
end
local _, approxRoll = roads.profile(bankEdge, 180, 1)
roads.beginFrame()
local _, exactRoll = roads.profile(bankEdge, 180, 1)
assert(math.abs(approxRoll - 0.10) > 0.01 and math.abs(exactRoll - 0.10) < 0.01,
    "incomplete bank roll probe is not cached and recovers exact roll next frame")
castRayStatic = origCast

do
    sim.reset()
    sim.setCatalog({ { weight = 2 }, { weight = 1 } })
    sim.setFoci({ { 1, -130, 0 } })
    sim.fill(12)
    local configs, rows = {}, sim.snapshot()
    for _, row in ipairs(rows) do configs[row[6]] = true end
    assert(configs[1] and configs[2], "sim picks multiple configs")
    sim.restore(rows)
    for _, row in ipairs(rows) do sim.resume(row[1], row[2], row[3], row[4], row[5]) end
    local restored = {}
    for _, row in ipairs(sim.snapshot()) do restored[row[1]] = row[6] end
    for _, row in ipairs(rows) do assert(restored[row[1]] == row[6]) end
    sim.restore({ { 1, 100, 0, 90, 0, 0 } })
    assert(sim.snapshot()[1][6] == 1, "legacy zero becomes the first config")

    local oldCreate, instances = createObject, {}
    createObject = function(kind)
        local object = oldCreate(kind)
        local originalSetHidden, originalSetField = object.setHidden, object.setField
        object.setHidden = function(self, hidden)
            self.hidden = hidden
            originalSetHidden(self, hidden)
        end
        object.setField = function(self, key, index, value)
            if key == "shapeName" then self.shape = value end
            originalSetField(self, key, index, value)
        end
        instances[#instances + 1] = object
        return object
    end
    local shapes = { [1] = "stock.dae", default = "stock.dae" }
    local camera = vec3(0, 0, 3)
    render.receive({ { 1, 100, 0, 90, 0, 2 } })
    render.update(0, camera, shapes)
    assert(#instances == 1 and instances[1].shape == "stock.dae" and not instances[1].hidden)
    shapes[2] = "custom.dae"
    render.update(0, camera, shapes)
    assert(#instances == 2 and instances[1].hidden and instances[2].shape == "custom.dae" and not instances[2].hidden)
    local updates = renderDataUpdates
    render.receive({ { 2, 200, 0, 90, 0, 0 } })
    render.update(0, camera, shapes)
    assert(#instances == 2 and instances[2].hidden and not instances[1].hidden and renderDataUpdates == updates + 1)
    render.reset()
    createObject = oldCreate
end

local configReads, spawnCalls, bakeLogs = {}, 0, {}
jsonReadFile = function(path)
    configReads[#configReads + 1] = path
    return { parts = {} }
end
log = function(level, _, message) bakeLogs[#bakeLogs + 1] = { level, message } end
extensions = { MPVehicleGE = { onVehicleSpawned = function() end }, hookUpdate = function() end }
be = { getObjectByID = function() end }
FS = { fileExists = function() return false end }
GPUMesh = { bng_getGPUMesh = function() return nil end }
quat = function(...) return {...} end
spawn = { spawnVehicle = function(_, vehicleConfig)
    spawnCalls = spawnCalls + 1
    assert(type(vehicleConfig) == "table" and vehicleConfig.parts, "spawn receives config table")
    if spawnCalls == 1 then return nil end
    return { getID = function() return 9 end, delete = function() end }
end }
serialize = function() error("serialize must not be used for spawn config") end
local bake = dofile("BeamJoyClient/lua/ge/extensions/beamjoy/ghostTrafficBake.lua")
bake.update(0, nil, true)
assert(not bake.getStatus(nil, true), "a missing position does not start a bake notice")
bake.update(0, nil, true)
bake.update(1, vec3(0, 0, 0), true)
assert(bake.getStatus(vec3(0, 0, 0), true) == "baking", "bake stays busy during retry cooldown")
assert(configReads[1] == "/vehicles/simple_traffic/vivace_base.pc", "jsonReadFile uses VFS-rooted path")
assert(spawnCalls == 1 and #bakeLogs > 0, "failed spawn is logged")
bake.update(2, vec3(0, 0, 0), true)
assert(spawnCalls == 2, "spawn retries after cooldown")
bake.reset()

local ffi = require("ffi")
ffi.cdef("typedef struct { unsigned int materialId, startIndex, indexCount; } gpuPrimitive_t;")
local vectors = {}
function vectors:dot(v) return self.x * v.x + self.y * v.y + self.z * v.z end
function vectors:cross(v)
    return vec3(self.y * v.z - self.z * v.y, self.z * v.x - self.x * v.z, self.x * v.y - self.y * v.x)
end
function vectors:normalized()
    local length = math.sqrt(self:dot(self))
    return vec3(self.x / length, self.y / length, self.z / length)
end
local vectorMeta = { __index = vectors }
vec3 = function(x, y, z) return setmetatable({ x = x, y = y, z = z }, vectorMeta) end
local function buffer(values)
    return function(_, target)
        for i, value in ipairs(values) do target[i - 1] = value end
    end
end
local invalidIndexRange, freedMeshes = false, 0
GPUMesh.bng_getGPUMesh = function()
    local meshes = {
        { "body", 0 }, { "CABIN_INTERIOR", 1 }, { "ENGINE", 2 }, { "badmaterial", 3 },
        { "glass", 4 }, { "mirror", 5 }, { "plate", 6 },
    }
    return {
        verticesCount = 3, normalsCount = 3, uv1Count = 3, indicesCount = 3,
        flexmeshesCount = #meshes, propmeshesCount = 0,
        verticesGet = buffer({ 0, -1, 0, 1, -1, 0, 0, 0, -1 }),
        normalsGet = buffer({ 0, 0, 1, 0, 0, 1, 0, 0, 1 }),
        uv1Get = buffer({ 0, 0.25, 1, 0, 0, 1 }), indicesGet = buffer({ 0, 1, 2 }),
        flexmeshes = function(_, index)
            local name, material = unpack(meshes[index + 1])
            return { meshName = name, primitivesCount = 1,
                primitivesGet = function(_, primitives)
                    local outside = invalidIndexRange and material == 0
                    primitives[0].startIndex = outside and 4 or 0
                    primitives[0].indexCount = outside and 0 or 3
                    primitives[0].materialId = material
                end }
        end,
        free = function() freedMeshes = freedMeshes + 1 end,
    }
end
spawn.spawnVehicle = function()
    return {
        getID = function() return 9 end, delete = function() end,
        getMaterialNames = function()
            return { "traffic_paint", "cab_paint", "engine_paint", "INVISIBLE", "windscreen_main",
                "mirror_glass", "mod_licenseplate" }
        end,
        getDirectionVector = function() return vec3(0, 1, 0) end,
        getDirectionVectorUp = function() return vec3(0, 0, 1) end,
    }
end
local dae, shape
local cacheData = {}
local originalOpen = io.open
io.open = function(path, mode)
    if not path:match("^/settings/beamjoy/ghostTraffic/") then return originalOpen(path, mode) end
    local data = cacheData[path]
    if not data then return nil end
    local position = 0
    return {
        read = function(_, count)
            if position >= #data then return nil end
            local chunk = data:sub(position + 1, position + count)
            position = position + #chunk
            return chunk
        end,
        seek = function(_, from, offset)
            assert(from == "set" or from == "end")
            position = (from == "end" and #data or 0) + (offset or 0)
            return position
        end,
        close = function() end,
    }
end
FS.directoryCreate = function() end
FS.fileExists = function(_, path) return path == shape or path == "/settings/beamjoy/ghostTraffic/vivace_base_v2.dae" end
writeFile = function(path, data) shape, dae, cacheData[path] = path, data, data end
local function prepareStockBake()
    bake.update(0, nil, false)
    bake.update(0, nil, false)
end
invalidIndexRange = true
prepareStockBake()
local rejected = bake.update(1, vec3(0, 0, 0), true)
assert(rejected.default == nil and shape == nil and freedMeshes == 1, "invalid GPU range rejects the bake")
bake.reset()
invalidIndexRange = false
local spawnValidSource = spawn.spawnVehicle
local removedSource = false
spawn.spawnVehicle = function()
    return {
        getID = function() error("bake source disappeared") end,
        delete = function() removedSource = true end,
    }
end
prepareStockBake()
bake.update(1, vec3(0, 0, 0), true)
assert(bake.update(0, vec3(0, 0, 0), true).default == nil and removedSource,
    "the bake handles a source that fails getID")
bake.reset()
spawn.spawnVehicle = spawnValidSource
prepareStockBake()
local baked = bake.update(1, vec3(0, 0, 0), true)
bake.update(0, vec3(0, 0, 0), true)
bake.update(0, vec3(0, 0, 0), true)
assert(baked[1] == shape and baked.default == shape and shape:match("/simple%.traffic_vivace_base_v7%.dae$"))
local matrix = '<matrix>1 0 0 0 0 1 0 0 0 0 1 0 0 0 0 1</matrix>'
for _, name in ipairs({ "base00", "start01", "nulldetail4" }) do
    assert(dae:find('id="' .. name .. '" name="' .. name .. '" type="NODE">' .. matrix, 1, true))
end
local levels = {}
for lod, material in dae:gmatch('<node id="ghost%d+_L(%d+)"[^>]+>.-symbol="([^"]+)"') do
    levels[material] = (levels[material] or "") .. " " .. lod
end
assert(levels.traffic_paint == " 110 45 18")
assert(levels.windscreen_main == " 110 45")
assert(levels.cab_paint == " 110" and levels.mirror_glass == " 110")
assert(not dae:find("engine_paint", 1, true) and not dae:find("INVISIBLE", 1, true)
    and not dae:find("mod_licenseplate", 1, true))
assert(dae:find('<material id="traffic_paint" name="traffic_paint">', 1, true))
assert(dae:find('<triangles material="traffic_paint"', 1, true))
assert(dae:find('symbol="traffic_paint" target="#traffic_paint"', 1, true))
assert(dae:find("0.00000 0.00000 0.00000 1.00000 0.00000 0.00000 0.00000 1.00000 1.00000", 1, true))
assert(dae:find("0.00000 0.75000 1.00000 1.00000 0.00000 0.00000", 1, true))
bake.reset()
local materialPath = "/vehicles/simple_traffic/main.materials.json"
local loadedMaterial
FS.findFiles = function() return { materialPath } end
loadJsonMaterialsFile = function(path) loadedMaterial = path end
assert(bake.update(0, nil, false)[1] == shape and loadedMaterial == materialPath, "cache hit loads stock materials")

local materialsLoaded, invalidReads = {}, 0
local cached = shape
loadJsonMaterialsFile = function(path) materialsLoaded[path] = (materialsLoaded[path] or 0) + 1 end
FS.findFiles = function(_, directory) return { directory .. "main.materials.json" } end
FS.fileExists = function(_, path) return path == cached or path == shape end
jsonReadFile = function(path)
    if path:find("/missing.pc", 1, true) then invalidReads = invalidReads + 1; return nil end
    return { parts = {} }
end
bake.reset()
bake.setCatalog({
    { model = "agenty_traffic_fixture", config = "missing" },
    { model = "simple_traffic", config = "vivace_base" },
    { model = "agenty_traffic_fixture", config = "sub/van" },
})
local partial = bake.update(0, nil, false)
for _ = 1, 3 do bake.update(0, nil, false) end
assert(partial[2] == cached and partial.default == cached and partial[1] == nil and partial[3] == nil)
for _ = 1, 5 do bake.update(2, vec3(0, 0, 0), true) end
assert(invalidReads == 5 and partial[1] == nil and partial[3] == nil)
bake.update(1, vec3(0, 0, 0), true)
bake.update(0, vec3(0, 0, 0), true)
bake.update(0, vec3(0, 0, 0), true)
assert(partial[3] and partial[3]:match("sub~van_v7%.dae$") and partial.default == cached)
assert(materialsLoaded["/vehicles/agenty_traffic_fixture/main.materials.json"] == 1)
assert(materialsLoaded["/vehicles/simple_traffic/main.materials.json"] == 1)

-- A cached stock shell keeps traffic visible when the host's third-party catalog is unavailable.
local fallbackPath = "/settings/beamjoy/ghostTraffic/simple.traffic_vivace_base_v7.dae"
local missingCatalog = { { model = "agenty_traffic_fixture", config = "missing" } }
bake.reset()
bake.setCatalog(missingCatalog)
FS.fileExists = function(_, path) return path == fallbackPath end
local fallbackShapes = bake.update(0, nil, false)
bake.update(0, nil, false)
assert(fallbackShapes.default == fallbackPath and fallbackShapes[1] == nil,
    "cached fallback is default without occupying a host catalog index")
local fallbackCam = vec3(0, 0, 3)
local oldFallbackCreate, fallbackObjects = createObject, {}
createObject = function(kind)
    local object = oldFallbackCreate(kind)
    local originalSetField, originalSetHidden = object.setField, object.setHidden
    object.setField = function(self, key, index, value)
        if key == "shapeName" then self.shape = value end
        originalSetField(self, key, index, value)
    end
    object.setHidden = function(self, hidden) self.hidden = hidden; originalSetHidden(self, hidden) end
    fallbackObjects[#fallbackObjects + 1] = object
    return object
end
render.receive({ { 91, 10, 0, 90, 0, 1 } })
render.update(0, fallbackCam, fallbackShapes)
assert(#fallbackObjects == 1 and fallbackObjects[1].shape == fallbackPath and not fallbackObjects[1].hidden,
    "render displays ghosts from fallback default")
render.reset()
createObject = oldFallbackCreate

-- If neither the catalog nor fallback is cached, exhaust catalog retries before baking fallback.
bake.reset()
bake.setCatalog(missingCatalog)
local fallbackBakes = 0
FS.fileExists = function(_, path) return path == fallbackPath and fallbackBakes > 0 end
spawn.spawnVehicle = function(model, config)
    if model == "agenty_traffic_fixture" then return nil end
    fallbackBakes = fallbackBakes + 1
    return { getID = function() return 9 end, delete = function() end,
        getMaterialNames = function() return { "traffic_paint" } end,
        getDirectionVector = function() return vec3(0, 1, 0) end,
        getDirectionVectorUp = function() return vec3(0, 0, 1) end }
end
local noFallback = bake.update(0, nil, false)
bake.update(0, nil, false)
assert(noFallback.default == nil and noFallback[1] == nil)
for _ = 1, 5 do bake.update(2, vec3(0, 0, 0), true) end
bake.update(1, vec3(0, 0, 0), true)
bake.update(0, vec3(0, 0, 0), true)
bake.update(0, vec3(0, 0, 0), true)
assert(fallbackBakes > 0 and noFallback.default == fallbackPath and noFallback[1] == nil,
    "fallback is baked after catalog attempts without replacing catalog indices")

-- A usable catalog model supersedes a cached fallback once its own bake completes.
bake.reset()
bake.setCatalog({ { model = "agenty_traffic_fixture", config = "available" } })
FS.fileExists = function(_, path) return path == fallbackPath or path == shape end
spawn.spawnVehicle = function()
    return { getID = function() return 9 end, delete = function() end,
        getMaterialNames = function() return { "traffic_paint" } end,
        getDirectionVector = function() return vec3(0, 1, 0) end,
        getDirectionVectorUp = function() return vec3(0, 0, 1) end }
end
local replacing = bake.update(0, nil, false)
bake.update(0, nil, false)
assert(replacing.default == fallbackPath and replacing[1] == nil)
bake.update(1, vec3(0, 0, 0), true)
bake.update(0, vec3(0, 0, 0), true)
bake.update(0, vec3(0, 0, 0), true)
assert(replacing[1] == shape and replacing.default == shape,
    "baked catalog default replaces the cached fallback")

local snapHandler, statePublishes = nil, 0
local malformedPacket, snapshotIds, handlers = nil, {}, {}
local catalogs = {}
local function noop() end
local callOrder = {}
local simSteps, obstacleUpdates, signalUpdates = {}, 0, 0
local poolPos, poolVehicle, renderPos, fillLimit, fillPerPlayer, fillAutoDistribute, renderSettings
package.loaded["ge/extensions/beamjoy/ghostTrafficRoads"] = {
    reset = noop, build = function() return true end,
    beginFrame = function() callOrder[#callOrder + 1] = "beginFrame" end,
}
package.loaded["ge/extensions/beamjoy/ghostTrafficSim"] = {
    reset = noop, setCatalog = noop, setFoci = noop, restore = noop, setSettings = noop,
    setObstacles = function() obstacleUpdates = obstacleUpdates + 1 end,
    setSignals = function() signalUpdates = signalUpdates + 1 end,
    advanceStep = function(dt, slice, slices)
        assert(slices == 4)
        simSteps[#simSteps + 1] = { dt, slice }
    end,
    snapshot = function()
        local rows = {}
        for _, id in ipairs(snapshotIds) do rows[#rows + 1] = { id, 0, 0, 0, 0, 1 } end
        return rows
    end,
    fill = function(limit, perPlayer, autoDistribute)
        fillLimit, fillPerPlayer, fillAutoDistribute = limit, perPlayer, autoDistribute
    end,
}
package.loaded["ge/extensions/beamjoy/ghostTrafficRender"] = {
    reset = noop,
    setSettings = function(settings) renderSettings = settings end,
    nearby = function() return {} end,
    update = function(_, camera)
        renderPos = camera
        callOrder[#callOrder + 1] = "render"
    end,
}
package.loaded["ge/extensions/beamjoy/ghostTrafficBake"] = {
    reset = noop, setCatalog = noop, update = function() return {} end, getStatus = noop,
}
AddEventHandler = function(_, callback) snapHandler = callback end
jsonDecode = function() return malformedPacket end
jsonEncode = function() return "[]" end
TriggerServerEvent = noop
local spectatedPos, ownPos, cameraPos = vec3(900, 900, 10), vec3(15, 20, 10), vec3(900, 900, 50)
local ownVehicle = { getID = function() return 1 end, getPosition = function() return ownPos end }
local spectatedVehicle = { getID = function() return 2 end, getPosition = function() return spectatedPos end }
local mpVehicles = { [1] = { gameVehicleID = 1, isLocal = true }, [2] = { gameVehicleID = 2, isLocal = false } }
extensions.MPVehicleGE.getVehicleByGameID = function(id) return mpVehicles[id] end
extensions.MPVehicleGE.getVehicles = function() return mpVehicles end
getCameraPosition = function() return cameraPos end
be.getPlayerVehicle = function() return spectatedVehicle end
be.getObjectByID = function(_, id) if id == 1 then return ownVehicle end end
be.getObjectCount = function() return 0 end
beamjoy_communications = {
    addHandler = function(name, callback) handlers[name] = callback; return name end,
    removeHandler = noop,
    send = function(name, gen, rows)
        if name == "ghostTrafficCatalog" then catalogs[#catalogs + 1] = { gen, rows } end
        if name == "ghostTrafficPoolRequestSpawn" then handlers.ghostTrafficPoolSpawnPermit(gen, rows, "permit:" .. rows) end
    end,
}
local files = {
    ["/vehicles/simple_traffic/"] = { "/vehicles/simple_traffic/vivace_base.pc", "/vehicles/simple_traffic/sedan_parked.pc",
        "/vehicles/simple_traffic/sedan.pc" },
    ["/vehicles/agenty_traffic_fixture/"] = {},
}
for i = 1, 12 do
    files["/vehicles/agenty_traffic_fixture/"][i] = "/vehicles/agenty_traffic_fixture/car" .. i .. ".pc"
end
local existing = { ["/vehicles/van/regional/van.pc"] = true, ["/vehicles/trailer/base.pc"] = true }
for _, paths in pairs(files) do
    for _, path in ipairs(paths) do existing[path] = true end
end
FS = {
    findFiles = function(_, directory, pattern) return pattern == "*.pc" and files[directory] or {} end,
    fileExists = function(_, path) return existing[path] end,
}
beamjoy_vehicles = { modelTypeCache = { trailer = "Trailer" } }
beamjoy_traffic = {
    data = { backend = "ghost", models = { "simple_traffic" } },
    preparePlateParts = noop,
    isNativeIdle = function() return true end,
    vehGroups = {
        regional = { entries = {
            { model = "van", config = "/vehicles/van/regional/van.pc" },
            { model = "agenty_traffic_fixture", config = "car1" },
            { model = "trailer", config = "base" },
            { model = "van", config = "missing" },
        } },
    },
    getMapRegion = function() return "northAmerica" end,
    getSmartSelectionWeight = function(info, region)
        assert(region == "northAmerica")
        return info.Population or 0
    end,
}
jsonReadFile = function(path)
    if path:find("info_sedan", 1, true) then return { Population = 100 } end
    if path:find("info_vivace_base", 1, true) then return { Population = 300 } end
end
local selection = {
    models = { "simple_traffic", "agenty_traffic_fixture", "vehGroup:regional" },
    weights = { simple_traffic = 20, agenty_traffic_fixture = 100, ["vehGroup:regional"] = 10 },
}
beamjoy_communications_ui = {
    send = function(name) assert(name == "BJGhostTrafficState"); statePublishes = statePublishes + 1 end,
    handlers = {},
    addHandler = function(name, callback)
        assert(name == "BJGhostTrafficStateRequest")
        beamjoy_communications_ui.handlers[1] = callback
        return 1
    end,
}
beamjoy_ghostTrafficPool = require("ge/extensions/beamjoy/ghostTrafficPool")
local origPoolUpdate = beamjoy_ghostTrafficPool.update
beamjoy_ghostTrafficPool.update = function(dt, pos, camera, roadReady, canSpawn, vehicle)
    poolPos, poolVehicle = pos, vehicle
    callOrder[#callOrder + 1] = "pool"
    return origPoolUpdate(dt, pos, camera, roadReady, canSpawn, vehicle)
end
local ghostTraffic = dofile("BeamJoyClient/lua/ge/extensions/beamjoy/ghostTraffic.lua")
ghostTraffic.onInit()
handlers.ghostTrafficState({ active = true, generation = 5, maxGhosts = 20 })
for _, bad in ipairs({ { "snapshot", 5, "bad", 1, 1, {} }, { "snapshot", 5, 1, "bad", 1, {} },
    { "snapshot", 5, 1, 1, "bad", {} } }) do
    malformedPacket = bad
    assert(pcall(snapHandler, "malformed"), "malformed snapshot fields are ignored")
end
do
    local assignment = { generation = 5, lastSnapshot = {}, foci = {}, selection = selection }
    handlers.ghostTrafficHostAssign(assignment)
    snapshotIds = { 42 }
    callOrder = {}
    ghostTraffic.onUpdate(4, 0.02)
    assert(#catalogs == 1 and assignment.selection == nil and assignment.lastSnapshot == nil,
        "the host releases the selection and initial snapshot after use")
end
assert(callOrder[1] == "beginFrame" and callOrder[2] == "pool" and callOrder[3] == "render",
    "onUpdate resets ray budget once before pool and render updates")
assert(poolPos == ownPos and poolVehicle == ownVehicle and renderPos == cameraPos,
    "spectating uses the own vehicle for the pool and camera position for rendering")
assert(#simSteps == 1 and simSteps[1][1] == 0.02 and simSteps[1][2] == 1
    and obstacleUpdates == 1 and signalUpdates == 1, "the first slice uses dtSim and refreshes obstacles")
ghostTraffic.onUpdate(0, 0.02)
ghostTraffic.onUpdate(0, 0.02)
ghostTraffic.onUpdate(0, 0.02)
assert(#simSteps == 4 and obstacleUpdates == 1 and signalUpdates == 1, "obstacles are refreshed once per cycle")
for slice = 2, 4 do
    assert(simSteps[slice][2] == slice and math.abs(simSteps[slice][1] - slice * 0.02) < 1e-6,
        "each slice gets the time elapsed since it last ran")
end
ghostTraffic.onUpdate(0, 0.02)
assert(simSteps[5][2] == 1 and math.abs(simSteps[5][1] - 0.08) < 1e-6 and obstacleUpdates == 2)
ghostTraffic.onUpdate(0, 0.20)
assert(simSteps[6][2] == 2 and simSteps[6][1] == 0.15, "a long interval caps the simulation step")
for _ = 1, 4 do ghostTraffic.onUpdate(0, 0) end
assert(simSteps[10][2] == 2 and simSteps[10][1] == 0,
    "elapsed time above the cap is discarded instead of delaying later frames")
assert(#catalogs == 1 and catalogs[1][1] == 5 and #catalogs[1][2] == 8)
local firstCatalog, present, modelWeights = catalogs[1][2], {}, {}
for _, entry in ipairs(firstCatalog) do
    local key = entry.model .. ":" .. entry.config
    assert(not present[key] and entry.weight >= 1 and entry.weight <= 10000)
    present[key] = true
    modelWeights[entry.model] = (modelWeights[entry.model] or 0) + entry.weight
end
assert(present["van:regional/van"] and modelWeights.agenty_traffic_fixture > modelWeights.simple_traffic)
assert(not present["simple_traffic:sedan_parked"] and not present["trailer:base"] and not present["van:missing"])
handlers.ghostTrafficCatalog(5, firstCatalog)
beamjoy_ghostTrafficPool.update = origPoolUpdate
handlers.ghostTrafficHostAssign({ generation = 6, lastSnapshot = {}, foci = {} })
ghostTraffic.onUpdate(5)
assert(#catalogs == 2 and #catalogs[2][2] == 2, "the host proposes at most once per generation")
selection.models = { "vehGroup:regional", "agenty_traffic_fixture", "simple_traffic" }
handlers.ghostTrafficHostAssign({ generation = 7, lastSnapshot = {}, foci = {}, selection = selection })
ghostTraffic.onUpdate(1)
for i, entry in ipairs(catalogs[3][2]) do
    assert(entry.model == firstCatalog[i].model and entry.config == firstCatalog[i].config
        and entry.weight == firstCatalog[i].weight, "deterministic catalog and source weights")
end
handlers.ghostTrafficHostAssign({ generation = 8, lastSnapshot = {}, foci = {},
    selection = { models = { "simple_traffic" }, smartSelection = true } })
ghostTraffic.onUpdate(1)
assert(catalogs[4][2][1].config == "vivace_base" and catalogs[4][2][1].weight > catalogs[4][2][2].weight)
do
    local assignment = { generation = 9, lastSnapshot = {}, foci = {},
        catalog = firstCatalog, catalogConfirmed = true, selection = selection }
    handlers.ghostTrafficHostAssign(assignment)
    assert(assignment.selection == nil, "a confirmed host assignment does not retain a selection")
    ghostTraffic.onUpdate(1)
    assert(#catalogs == 4, "a replacement host keeps the confirmed catalog")
end
handlers.ghostTrafficCatalog(10, firstCatalog)
handlers.ghostTrafficState({ active = true, generation = 10, catalogConfirmed = false })
handlers.ghostTrafficHostAssign({ generation = 10, lastSnapshot = {}, foci = {}, selection = selection })
ghostTraffic.onUpdate(1)
assert(#catalogs == 4, "a catalog received ahead of state is preserved for its generation")
local serviceConfigs = { "bastion_taxi", "van_delivery", "fullsize_taxi", "van_cargobox",
    "pickup_d45", "van_beamcom", "midsize_turboburger" }
for _, config in ipairs(serviceConfigs) do
    local path = "/vehicles/simple_traffic/" .. config .. ".pc"
    table.insert(files["/vehicles/simple_traffic/"], path)
    existing[path] = true
end
handlers.ghostTrafficHostAssign({ generation = 11, lastSnapshot = {}, foci = {}, settings = { ghostAllowServices = true } })
ghostTraffic.onUpdate(1)
assert(#catalogs[5][2] == 8, "services are allowed by default")
handlers.ghostTrafficHostAssign({ generation = 12, lastSnapshot = {}, foci = {},
    settings = { ghostAllowServices = false, ghostMaxGhosts = 32, ghostGhostsPerPlayer = 4 } })
ghostTraffic.onUpdate(1)
assert(#catalogs[6][2] == 2, "all seven service presets are excluded")
assert(fillLimit == 32 and fillPerPlayer == 4)
handlers.ghostTrafficState({ active = true, generation = 12,
    settings = { ghostAllowServices = false, ghostMaxGhosts = 16, ghostGhostsPerPlayer = 2, ghostLampScale = 40,
        ghostAutoDistribute = true } })
ghostTraffic.onUpdate(1)
assert(#catalogs == 6 and fillLimit == 16 and fillPerPlayer == 2 and renderSettings.ghostLampScale == 40,
    "live state updates reach the existing host without rebuilding the catalog")
assert(fillAutoDistribute == true, "host passes the automatic distribution setting to the simulation")
do
    local configs = {}
    for _, family in ipairs({ "bastion", "covet", "etkc", "etki", "roamer", "pickup", "van", "vivace" }) do
        for trim = 1, (family == "etkc" or family == "etki") and 4 or 2 do
            local path = "/vehicles/simple_traffic/" .. family .. "_" .. trim .. ".pc"
            configs[#configs + 1], existing[path] = path, true
        end
    end
    files["/vehicles/simple_traffic/"] = configs
    jsonReadFile = function(path)
        if path:find("info_van_2", 1, true) then return { Population = 200 } end
        return { Population = 100 }
    end
    for index, smart in ipairs({ false, true }) do
        handlers.ghostTrafficHostAssign({ generation = 12 + index, lastSnapshot = {}, foci = {},
            selection = { models = { "simple_traffic" }, smartSelection = smart } })
        ghostTraffic.onUpdate(1)
        local choices = catalogs[6 + index][2]
        assert(#choices == 8)
        local families = {}
        for _, entry in ipairs(choices) do
            local family = entry.config:match("^([^_/]+)")
            assert(not families[family], "a second trim must not displace a family")
            families[family] = true
        end
        if smart then
            assert(choices[1].config == "van_2" and choices[1].weight > choices[2].weight,
                "smart selection ranks the best-weighted family and trim first")
        end
    end
    jsonReadFile = function() return { Population = 0 } end
    handlers.ghostTrafficHostAssign({ generation = 15, lastSnapshot = {}, foci = {},
        selection = { models = { "simple_traffic" }, smartSelection = true } })
    ghostTraffic.onUpdate(1)
    local choices = catalogs[9][2]
    assert(#choices == 8)
    local families = {}
    for _, entry in ipairs(choices) do
        local family = entry.config:match("^([^_/]+)")
        assert(not families[family] and entry.weight == 10000,
            "all-zero smart weights fall back to equal weight across distinct families")
        families[family] = true
    end
end
do
    local function compactJson(value)
        if type(value) == "number" then return tostring(value) end
        local items = {}
        for i, item in ipairs(value) do items[i] = compactJson(item) end
        return "[" .. table.concat(items, ",") .. "]"
    end
    local packets, encoded
    jsonEncode = function(packet)
        assert(not encoded, "encoding is paced along with transmission")
        encoded = packet
        return compactJson(packet)
    end
    TriggerServerEvent = function(event, data)
        assert(event == "BJGhostTrafficSnap" and #data < 3800)
        packets[#packets + 1], encoded = encoded, nil
    end
    packets, snapshotIds = {}, {}
    handlers.ghostTrafficHostAssign({ generation = 16, lastSnapshot = {}, foci = {} })
    for i = 1, 152 do snapshotIds[i] = i end
    for _ = 1, 12 * 15 do
        local sent = #packets
        ghostTraffic.onUpdate(1 / 15)
        assert(#packets - sent <= 1, "a four-part snapshot sends at most one chunk per frame")
    end
    local completed = 0
    for i, packet in ipairs(packets) do
        local part = (i - 1) % 4 + 1
        assert(packet[2] == completed + 1 and packet[3] == part and packet[4] == 4
            and #packet[5] == (part == 4 and 2 or 50), "152 rows arrive in one ordered sequence")
        if part == 4 then completed = completed + 1 end
    end
    assert(completed > 0, "at 15 FPS complete 152-row snapshots arrive within 12 seconds")

    packets, snapshotIds = {}, {}
    handlers.ghostTrafficHostAssign({ generation = 17, lastSnapshot = {}, foci = {} })
    for i = 1, 201 do snapshotIds[i] = i end
    ghostTraffic.onUpdate(0.2)
    assert(#packets == 2 and packets[1][4] == 5, "a five-part snapshot starts with two chunks")
    ghostTraffic.onUpdate(0.02)
    assert(#packets == 4)
    ghostTraffic.onUpdate(0.02)
    assert(#packets == 5)
    for part, packet in ipairs(packets) do
        assert(packet[2] == packets[1][2] and packet[3] == part, "paced chunks arrive in order")
    end
    assert(#packets[5][5] == 1)
    ghostTraffic.onUpdate(0.2)
    local inFlight = packets[6][2]
    snapshotIds[1], snapshotIds[101] = 1001, 1101
    ghostTraffic.onUpdate(0.2)
    assert(#packets == 9 and packets[8][2] == inFlight and packets[8][3] == 3 and packets[8][5][1][1] == 101,
        "the next scheduled tick drains the original snapshot within the frame budget")
    ghostTraffic.onUpdate(1.01)
    assert(#packets == 10 and packets[10][2] == inFlight and packets[10][3] == 5,
        "a long frame finishes the original snapshot without sending a new one")
    ghostTraffic.onUpdate(0)
    assert(#packets == 10, "skipped snapshot ticks do not accumulate")
    ghostTraffic.onUpdate(0.2)
    assert(#packets == 12 and packets[11][2] == inFlight + 1 and packets[11][3] == 1
        and packets[11][5][1][1] == 1001, "the next snapshot uses fresh rows")
    ghostTraffic.onClientEndMission()
    handlers.ghostTrafficHostAssign({ generation = 20, lastSnapshot = {}, foci = {} })
    ghostTraffic.onUpdate(0)
    assert(#packets == 12, "clearing and reassigning discards pending chunks")
    ghostTraffic.onUpdate(0.2)
    assert(#packets == 14 and packets[13][1] == 20 and packets[13][2] == 1)
    handlers.ghostTrafficState({ active = true, generation = 21 })
    handlers.ghostTrafficHostAssign({ generation = 21, lastSnapshot = {}, foci = {} })
    ghostTraffic.onUpdate(0)
    assert(#packets == 14, "a generation change discards pending chunks")

    packets = {}
    for i = 1, 1001 do snapshotIds[i] = 2147483647 - i end
    ghostTraffic.onUpdate(5.01)
    assert(#packets == 7, "a twenty-part snapshot starts with seven chunks")
    for _ = 1, 2 do
        local sent = #packets
        ghostTraffic.onUpdate(0.05)
        assert(#packets > sent and #packets - sent <= 7, "a large snapshot keeps draining at 20 FPS")
    end
    assert(#packets == 20, "all twenty chunks arrive within one snapshot interval")
    for part, packet in ipairs(packets) do
        assert(packet[2] == packets[1][2] and packet[3] == part and packet[4] == 20 and #packet[5] == 50,
            "the client sends at most 1000 rows in order")
    end

    for count = 1, 20 do
        packets, snapshotIds = {}, {}
        for i = 1, 50 * count do snapshotIds[i] = i end
        local budget = count > 4 and math.ceil(count / 3) or 1
        for _ = 1, math.ceil(count / budget) do
            local sent = #packets
            ghostTraffic.onUpdate(0.2)
            assert(#packets - sent == math.min(budget, count - sent), "every snapshot respects its frame budget")
        end
        for part, packet in ipairs(packets) do
            assert(packet[2] == packets[1][2] and packet[3] == part and packet[4] == count and #packet[5] == 50,
                "all parts of each snapshot arrive in order")
        end
    end

    packets = {}
    ghostTraffic.onUpdate(0.2)
    assert(#packets == 7)
    handlers.ghostTrafficState({ active = false, generation = 21 })
    ghostTraffic.onUpdate(0.2)
    handlers.ghostTrafficState({ active = true, generation = 21 })
    ghostTraffic.onUpdate(0)
    assert(#packets == 7, "disabling traffic immediately discards pending chunks")

    local previousSeq = packets[7][2]
    snapshotIds = {}
    handlers.ghostTrafficHostAssign({ generation = 21, lastSnapshot = {}, foci = {} })
    ghostTraffic.onUpdate(0.2)
    assert(#packets == 8 and packets[8][1] == 21 and packets[8][2] == previousSeq + 1,
        "reassigning the same generation continues the snapshot sequence")
end
do
    local hostSim = package.loaded["ge/extensions/beamjoy/ghostTrafficSim"]
    local hostRoads = package.loaded["ge/extensions/beamjoy/ghostTrafficRoads"]
    local buildRoads, sendPacket = hostRoads.build, TriggerServerEvent
    local changes = {}
    hostSim.restore = function(rows) changes[#changes + 1] = { "restore", rows } end
    hostSim.pause = function(...) changes[#changes + 1] = { "pause", ... } end
    hostSim.resume = function(...) changes[#changes + 1] = { "resume", ... } end
    local row = { 1, 250, 120, 90, 100, 1 }
    local initialSnapshot = { row }
    local assignment = { generation = 22, lastSnapshot = initialSnapshot, foci = {} }
    local sent = 0
    TriggerServerEvent = function(event, data)
        sendPacket(event, data)
        sent = sent + 1
    end
    hostRoads.build = function() return false end
    handlers.ghostTrafficHostAssign(assignment)
    handlers.ghostTrafficSimPause(22, 1, row)
    ghostTraffic.onUpdate(0.2)
    assert(#changes == 0 and sent == 0 and assignment.lastSnapshot == initialSnapshot,
        "unready roads preserve the initial snapshot and delay restore, pause and transmission")
    hostRoads.build = buildRoads
    ghostTraffic.onUpdate(0)
    assert(#changes == 2 and changes[1][1] == "restore" and changes[1][2] == initialSnapshot
        and changes[2][3] == row and assignment.lastSnapshot == nil and sent == 1,
        "ready roads restore and release the initial snapshot before transmission")
    hostRoads.build = function() return false end
    ghostTraffic.onUpdate(0.2)
    assert(#changes == 2 and sent == 2, "a released snapshot does not block transmission when roads are unready")
    hostRoads.build, TriggerServerEvent = buildRoads, sendPacket

    changes = {}
    handlers.ghostTrafficHostAssign({ generation = 23, lastSnapshot = { row }, foci = {} })
    handlers.ghostTrafficSimPause(23, 1, row)
    handlers.ghostTrafficHostAssign({ generation = 24, lastSnapshot = { row }, foci = {} })
    handlers.ghostTrafficSimPause(23, 1, row)
    handlers.ghostTrafficSimResume(23, 1, 20, 0, 90, 0, 1)
    handlers.ghostTrafficSimPause(24, 1, row)
    handlers.ghostTrafficSimResume(24, 1, 40, 0, 90, 0, 1)
    ghostTraffic.onUpdate(0)
    assert(#changes == 2 and changes[1][1] == "restore" and changes[2][1] == "resume" and changes[2][3] == 40,
        "new generation discards old pause and resume commands and applies the latest current command after restore")
end
ghostTraffic.onClientEndMission()
assert(beamjoy_communications_ui.handlers[1])
ghostTraffic.onExtensionUnloaded()
assert(not beamjoy_communications_ui.handlers[1], "unload removes the state request handler from the upstream registry")
assert(statePublishes > 0, "clear publishes inactive state")

-- Run the loading lifecycle through the real bake and pool with engine stand-ins.
do
    local path = "ge/extensions/beamjoy/ghostTraffic"
    package.loaded[path .. "Bake"] = bake
    local client = require(path)
    local mp, nativeIdle = extensions.MPVehicleGE, true
    local originalHook, getMesh = mp.onVehicleSpawned, GPUMesh.bng_getGPUMesh
    local loading, toasts, poolIds, objects = {}, {}, {}, {}
    local bakeKey, poolKey = "beamjoy.ghostTraffic.baking", "beamjoy.ghostTraffic.spawningPool"
    local bakeAttempts, deletes, hookUpdates = 0, 0, 0
    local failSpawn, failDelete, failHook, showPosition
    uiHelpers = {
        applyLoading = function(value) loading[#loading + 1] = value end,
        toastInfo = function(value) toasts[#toasts + 1] = value end,
    }
    beamjoy_lang = { translate = function(key) return "translated " .. key end }
    beamjoy_traffic.isNativeIdle = function() return nativeIdle end
    beamjoy_vehicles.markVehicleAsAi = noop
    be.getObjectByID = function(_, id) return id == 1 and ownVehicle or objects[id] end
    mp.getVehicleByServerID = function(serverVID) return mpVehicles[tonumber(serverVID:match("%d+$"))] end
    ownVehicle.getPosition = function() if showPosition then return ownPos end end
    getCameraPosition = ownVehicle.getPosition
    FS.fileExists = function(_, filename) return filename == shape end
    FS.directoryCreate = noop
    jsonReadFile = function() return { parts = {} } end
    extensions.hookUpdate = function()
        hookUpdates = hookUpdates + 1
        if failHook then error("hook update failed") end
    end
    spawn.spawnVehicle = function(_, _, _, _, options)
        if options.vehicleName then
            bakeAttempts = bakeAttempts + 1
            if failSpawn then failSpawn = false; return end
            local source = spawnValidSource()
            source.delete = function()
                assert(mp.onVehicleSpawned == originalHook, "restore the native hook before deleting the bake source")
                deletes = deletes + 1
                if failDelete then error("source delete failed") end
            end
            return source
        end
        local id = #poolIds + 10
        poolIds[#poolIds + 1] = id
        mpVehicles[id] = { gameVehicleID = id, serverVehicleString = "0-" .. id, isLocal = true }
        objects[id] = {
            getID = function() return id end, queueLuaCommand = noop, setActive = noop,
            setPositionRotation = noop, setMeshAlpha = noop,
            delete = function() objects[id], mpVehicles[id] = nil, nil end,
        }
        return objects[id]
    end
    local gen = 30
    local function start(cachedShape)
        gen = gen + 1
        loading, toasts, poolIds = {}, {}, {}
        shape = cachedShape
        handlers.ghostTrafficState({ active = true, generation = gen, reset = true, catalogConfirmed = true,
            catalog = { { model = "simple_traffic", config = "vivace_base" } } })
        handlers.ghostTrafficPoolQuota(gen, 2)
    end
    local function assertStopped()
        assert(#loading == 2 and loading[1] == true and loading[2] == false, "loading starts and stops exactly once")
    end
    local function prepareClientBake()
        client.onUpdate(0)
        client.onUpdate(0)
    end
    client.onInit()
    start()
    client.onUpdate(0)
    showPosition, GPUMesh.bng_getGPUMesh = true, nil
    client.onUpdate(0)
    assert(#loading == 0 and #toasts == 0, "no loading while waiting for a position or GPUMesh")
    GPUMesh.bng_getGPUMesh, failSpawn = getMesh, true
    client.onUpdate(0.1)
    client.onUpdate(0.1)
    assert(#loading == 1 and #toasts == 1 and toasts[1] == "translated " .. bakeKey and bakeAttempts == 1)
    client.onUpdate(2)
    client.onUpdate(0)
    assert(#loading == 1 and #toasts == 1, "the bake notice remains through capture and write")
    client.onUpdate(0)
    assert(#loading == 1 and #toasts == 2 and toasts[2] == "translated " .. poolKey and bakeAttempts == 2,
        "bake retry moves directly to the spawn notice")
    for i = 1, 2 do
        client.onUpdate(0.2)
        client.onUpdate(0.2)
        assert(#poolIds == i and #toasts == 2 and #loading == 1)
        handlers.ghostTrafficRealState(gen, { serverVID = "0-" .. poolIds[i], active = false })
        client.onUpdate(0.2)
        if i == 1 then client.onUpdate(1) end
    end
    assertStopped()
    local cachedShape = shape
    client.onServerLeave()

    start(cachedShape)
    local pool = beamjoy_ghostTrafficPool
    client.onUpdate(0.1)
    assert(#poolIds == 1 and pool.getStatus(ownPos, true) == "spawning" and loading[1] == true)

    showPosition = false
    assert(not pool.getStatus(nil, true), "a pending vehicle does not hold loading without a position")
    client.onUpdate(0.1)
    assertStopped()
    assert(objects[poolIds[1]], "losing the position leaves the pending vehicle in the pool")

    showPosition = true
    client.onUpdate(0.1)
    assert(#loading == 3 and loading[3] == true and #toasts == 1, "loading resumes without repeating the toast")
    extensions.MPVehicleGE = nil
    assert(not pool.getStatus(ownPos, true), "a pending vehicle does not hold loading without BeamMP")
    client.onUpdate(0.1)
    assert(#loading == 4 and loading[4] == false and objects[poolIds[1]])
    extensions.MPVehicleGE = mp
    client.onServerLeave()

    start()
    prepareClientBake()
    client.onUpdate(0.1)
    assert(mp.onVehicleSpawned ~= originalHook and #toasts == 1)
    handlers.ghostTrafficState({ active = false, generation = gen })
    assertStopped()
    assert(mp.onVehicleSpawned == originalHook)

    start(cachedShape)
    assert(not pool.getStatus(nil, true) and not pool.getStatus(ownPos, false))
    extensions.MPVehicleGE = nil
    assert(not pool.getStatus(ownPos, true), "no pool loading while BeamMP is unavailable")
    extensions.MPVehicleGE = mp
    client.onUpdate(0.1)
    assert(#poolIds == 1 and toasts[1] == "translated " .. poolKey)
    handlers.ghostTrafficState({ active = true, generation = gen + 1, reset = true })
    assertStopped()
    assert(not objects[poolIds[1]], "generation change removes the pending pool vehicle")
    gen = gen + 1

    start()
    prepareClientBake()
    client.onUpdate(0.1)
    client.onClientEndMission()
    client.onServerLeave()
    assertStopped()
    assert(mp.onVehicleSpawned == originalHook, "mission end restores the hook during an active bake")

    start()
    prepareClientBake()
    client.onUpdate(0.1)
    local beforeDeletes, beforeHooks = deletes, hookUpdates
    failDelete = true
    client.onUpdate(1)
    client.onUpdate(0)
    local ok, err = pcall(client.onUpdate, 0)
    assert(not ok and err:find("source delete failed", 1, true))
    assertStopped()
    client.onClientEndMission()
    assert(mp.onVehicleSpawned == originalHook and deletes == beforeDeletes + 1 and hookUpdates == beforeHooks + 1,
        "clear after a failed delete does not reuse the source or restore the hook again")
    failDelete = false

    start()
    failSpawn = true
    prepareClientBake()
    client.onUpdate(0.1)
    failHook, beforeHooks = true, hookUpdates
    ok, err = pcall(client.onUpdate, 2)
    assert(not ok and err:find("hook update failed", 1, true))
    assertStopped()
    client.onServerLeave()
    assert(mp.onVehicleSpawned == originalHook and hookUpdates == beforeHooks + 2,
        "hook installation and restoration may both fail without retaining the temporary hook")
    failHook = false

    start()
    nativeIdle = false
    uiHelpers.applyLoading(true)
    client.onUpdate(0.1)
    assert(#loading == 1 and #toasts == 0, "native spawning blocks ghost baking")
    uiHelpers.applyLoading(false)
    nativeIdle = true
    client.onUpdate(0.1)
    assert(#loading == 3 and loading[3] == true and #toasts == 1)
    nativeIdle = false
    uiHelpers.applyLoading(true)
    handlers.ghostTrafficState({ active = false, generation = gen })
    assert(#loading == 4 and loading[4] == true, "ghost cancellation preserves native loading")
    nativeIdle = true
    uiHelpers.applyLoading(false)
    client.onUpdate(0.1)
    assert(#loading == 5 and loading[5] == false)

    start(cachedShape)
    client.onUpdate(0.1)
    assert(#poolIds == 1 and toasts[1] == "translated " .. poolKey)
    client.onExtensionUnloaded()
    client.onServerLeave()
    assertStopped()
    assert(not objects[poolIds[1]], "unload removes the pending pool vehicle")
end
io.open = originalOpen
print("ghost traffic client regression PASS")
