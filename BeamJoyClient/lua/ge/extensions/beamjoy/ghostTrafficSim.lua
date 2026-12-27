-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local KEEP, SPAWN, DESPAWN = 350, 450, 520
local ghosts, foci, nextId = {}, {}, 0

local function nearest(x, y)
    local index, best = nil, math.huge
    for i, focus in ipairs(foci) do
        local d2 = (x - focus[2]) ^ 2 + (y - focus[3]) ^ 2
        if d2 < best then index, best = i, d2 end
    end
    return index, best
end

local function setFoci(positions)
    foci = positions or {}
end

local function project(x, y, yaw, speed, flags, radius)
    local angle = math.rad(yaw)
    local edge, s, lane = roads.closest(x / 10, y / 10, math.sin(angle), math.cos(angle), radius)
    if edge then return { edge = edge, s = s, lane = lane, speed = speed / 10, flags = flags } end
end

local function restore(rows)
    ghosts, nextId = {}, 0
    for _, row in ipairs(rows or {}) do
        local id = row[1]
        ghosts[id] = project(row[2], row[3], row[4], row[5], row[6], 25)
        nextId = math.max(nextId, id)
    end
end

local function laneOccupancy()
    local occupancy = {}
    for _, ghost in pairs(ghosts) do
        if not ghost.paused then
            local lanes = occupancy[ghost.edge] or {}
            occupancy[ghost.edge] = lanes
            local queue = lanes[ghost.lane] or {}
            lanes[ghost.lane] = queue
            table.insert(queue, ghost)
        end
    end
    for _, lanes in pairs(occupancy) do
        for _, queue in pairs(lanes) do
            table.sort(queue, function(a, b) return a.s < b.s end)
            for i, ghost in ipairs(queue) do ghost.leader = queue[i + 1] end
        end
    end
    return occupancy
end

local function pickNext(edge)
    local best, score
    for _, candidate in ipairs(edge.next) do
        if candidate.to ~= edge.from then
            local weight = edge.dx * candidate.dx + edge.dy * candidate.dy + math.random() * 1.4
            if not score or weight > score then best, score = candidate, weight end
        end
    end
    return best or edge.next[1]
end

local function advance(dt)
    laneOccupancy()
    for _, ghost in pairs(ghosts) do
        if not ghost.paused then
            local desired = ghost.edge.speed
            if ghost.leader then
                local gap = ghost.leader.s - ghost.s
                desired = math.min(desired, math.max(0, (gap - 6) * 0.8))
            end
            ghost.speed = math.max(0, math.min(ghost.speed + 4 * dt, math.max(desired, ghost.speed - 9 * dt)))
            ghost.s = ghost.s + ghost.speed * dt
            while ghost.s >= ghost.edge.length do
                local edge = pickNext(ghost.edge)
                if not edge then
                    ghost.s, ghost.speed = ghost.edge.length - 0.01, 0
                    break
                end
                ghost.s = ghost.s - ghost.edge.length
                ghost.edge, ghost.lane = edge, math.min(ghost.lane, #edge.lanes)
            end
        end
    end
end

local function fill(limit)
    local counts, candidates, spawned = {}, {}, {}
    local total = 0
    for id, ghost in pairs(ghosts) do
        local x, y = roads.point(ghost.edge, ghost.s, ghost.lane)
        local index, d2 = nearest(x, y)
        if ghost.paused then
            total = total + 1
        elseif d2 > DESPAWN ^ 2 then
            ghosts[id] = nil
        else
            counts[index] = (counts[index] or 0) + 1
            total = total + 1
        end
    end
    if total >= limit or #foci == 0 then return spawned end
    for i, focus in ipairs(foci) do candidates[i] = roads.nearby(focus[2], focus[3], SPAWN) end
    -- Give each occupied area an opportunity. Overlapping bubbles share the same ID space.
    for attempt = 1, math.min(64, (limit - total) * 8) do
        if total >= limit then break end
        local index, count
        for i, choices in ipairs(candidates) do
            local populated = counts[i] or 0
            if #choices > 0 and (not count or populated < count or (populated == count and (i + attempt) % #foci == 0)) then
                index, count = i, populated
            end
        end
        if not index then break end
        -- If the emptiest focus has little suitable road, still try its neighbours.
        if attempt % 3 == 0 then index = (attempt / 3 - 1) % #foci + 1 end
        local list = candidates[index]
        if #list > 0 then
            local edge = list[math.random(#list)]
            local s, lane = math.random() * edge.length, math.random(#edge.lanes)
            local x, y = roads.point(edge, s, lane)
            local closestFocus, d2 = nearest(x, y)
            local clear = d2 > KEEP ^ 2 and d2 < SPAWN ^ 2
            if clear then
                for _, other in pairs(ghosts) do
                    if not other.paused then
                        local ox, oy = roads.point(other.edge, other.s, other.lane)
                        if (x - ox) ^ 2 + (y - oy) ^ 2 < 36 then clear = false; break end
                    end
                end
            end
            if clear then
                nextId = nextId + 1
                ghosts[nextId] = { edge = edge, s = s, lane = lane, speed = edge.speed, flags = 0 }
                spawned[#spawned + 1] = nextId
                total = total + 1
                counts[closestFocus] = (counts[closestFocus] or 0) + 1
            end
        end
    end
    return spawned
end

local function snapshot()
    local rows = {}
    for id, ghost in pairs(ghosts) do
        local x, y = roads.point(ghost.edge, ghost.s, ghost.lane)
        local yaw = math.floor(math.deg(math.atan2(ghost.edge.dx, ghost.edge.dy)) + 0.5) % 360
        rows[#rows + 1] = { id, math.floor(x * 10 + 0.5), math.floor(y * 10 + 0.5),
            yaw, math.floor(ghost.speed * 10 + 0.5), ghost.flags }
    end
    return rows
end

M.advance = advance
M.fill = fill
M.snapshot = snapshot
M.restore = restore
M.pause = function(id)
    if ghosts[id] then ghosts[id].paused = true end
end
M.resume = function(id, x, y, yaw, speed)
    local previous = ghosts[id]
    ghosts[id] = project(x, y, yaw, speed, previous and previous.flags or 0, 60)
    nextId = math.max(nextId, id)
end
M.setFoci = setFoci
M.reset = function() ghosts, foci, nextId = {}, {}, 0 end
return M
