-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local KEEP, SPAWN, DESPAWN = 350, 450, 520
local CELL, LOOK_AHEAD = 25, 32
local ghosts, foci, obstacles, nextId = {}, {}, {}, 0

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

local function indexPositions()
    local grid, positions = {}, {}
    local function insert(position)
        local ix, iy = math.floor(position.x / CELL), math.floor(position.y / CELL)
        local column = grid[ix] or {}
        grid[ix] = column
        local cell = column[iy] or {}
        column[iy] = cell
        cell[#cell + 1] = position
    end
    for id, ghost in pairs(ghosts) do
        if not ghost.paused then
            local x, y = roads.point(ghost.edge, ghost.s, ghost.lane)
            local position = { id = id, x = x, y = y, hx = ghost.edge.dx, hy = ghost.edge.dy, speed = ghost.speed }
            positions[ghost] = position
            insert(position)
        end
    end
    for _, obstacle in ipairs(obstacles) do insert(obstacle) end
    return grid, positions
end

local function mustYield(position, other, dx, dy)
    if not other.id then return true end
    local cross = position.hx * other.hy - position.hy * other.hx
    local distance = (dx * other.hy - dy * other.hx) / cross
    local otherDistance = (dx * position.hy - dy * position.hx) / cross
    if distance < 0 then return false end
    local difference = distance - math.max(0, otherDistance)
    return difference > 0.1 or (math.abs(difference) <= 0.1 and other.id < position.id)
end

local function trafficLimit(grid, position, desired)
    local x, y, hx, hy = position.x, position.y, position.hx, position.hy
    local gap = math.huge
    local r = LOOK_AHEAD + 1 -- Includes the lateral tolerance at the far end of the search.
    for ix = math.floor((x - r) / CELL), math.floor((x + r) / CELL) do
        local column = grid[ix]
        if column then
            for iy = math.floor((y - r) / CELL), math.floor((y + r) / CELL) do
                local cell = column[iy]
                if cell then
                    for _, other in ipairs(cell) do
                        local dx, dy = other.x - x, other.y - y
                        local ahead = dx * hx + dy * hy
                        if ahead > 0 and ahead < LOOK_AHEAD then
                            local lateral = math.abs(dx * hy - dy * hx)
                            local dot = other.hx and other.hy and (hx * other.hx + hy * other.hy)
                            local crossing = ahead < 20 and lateral < 5.5 and dot and dot > -0.3 and dot < 0.45
                            if crossing and mustYield(position, other, dx, dy) then
                                desired = 0
                                gap = math.min(gap, ahead)
                            end
                            -- A stopped crossing ghost still follows the intersection priority.
                            if lateral < 2.4 and not (crossing and other.id)
                                and (not dot or dot > 0.4 or (other.speed and other.speed < 1.5)) then
                                gap = math.min(gap, ahead)
                                desired = math.min(desired, math.max(0, (ahead - 7) * 0.8))
                            end
                        end
                    end
                end
            end
        end
    end
    return desired, gap
end

local function move(ghost, dt, grid, position)
    local desired, gap = trafficLimit(grid, position, ghost.edge.speed)
    local leader = ghost.leader
    if leader then
        local laneGap = leader.s - ghost.s
        desired = math.min(desired, math.max(0, (laneGap - 6) * 0.8))
        gap = math.min(gap, laneGap)
    end
    local braking = gap < 6.5 and 14 or 9
    ghost.speed = math.max(0, math.min(ghost.speed + 4 * dt, math.max(desired, ghost.speed - braking * dt)))
    if gap < 5.5 then ghost.speed = 0 end
    local step = math.min(ghost.speed * dt, math.max(0, gap - 6))
    if dt > 0 then ghost.speed = step / dt end
    ghost.s = ghost.s + step
    if leader then ghost.s = math.max(0, math.min(ghost.s, leader.s - 6)) end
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

local function advance(dt)
    local grid, positions = indexPositions()
    for _, lanes in pairs(laneOccupancy()) do
        for _, queue in pairs(lanes) do
            -- Queue order keeps the leader on its original edge until its follower moves.
            for _, ghost in ipairs(queue) do
                move(ghost, dt, grid, positions[ghost])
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
                for _, obstacle in ipairs(obstacles) do
                    if (x - obstacle.x) ^ 2 + (y - obstacle.y) ^ 2 < 15 ^ 2 then clear = false; break end
                end
            end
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
M.setObstacles = function(list) obstacles = list or {} end
M.reset = function() ghosts, foci, obstacles, nextId = {}, {}, {}, 0 end
return M
