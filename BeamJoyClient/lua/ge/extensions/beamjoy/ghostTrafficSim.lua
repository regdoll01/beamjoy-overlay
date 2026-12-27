-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local KEEP, SPAWN_MIN, SPAWN, DESPAWN = 120, 140, 340, 420
local CELL, LOOK_AHEAD, MAX_LOOK_AHEAD = 25, 36, 72
local STOP_GAP_REAL, STOP_GAP_GHOST, MIN_GAP_GHOST = 7.5, 6.5, 6.0
local A_MAX, B_COMF, T_HEAD = 2.5, 3.0, 1.1
local ghosts, foci, obstacles, signals, nextId = {}, {}, {}, nil, 0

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

local function ensureNextEdge(ghost)
    local nextList = ghost.edge.next
    if not nextList or #nextList == 0 then
        ghost.nextEdge = nil
        return nil
    end
    if ghost.nextEdge then
        for _, candidate in ipairs(nextList) do
            if candidate == ghost.nextEdge then return ghost.nextEdge end
        end
    end
    ghost.nextEdge = pickNext(ghost.edge)
    return ghost.nextEdge
end

local function lateralLimit(hx, hy, other, extra)
    if other.hx and other.hy then
        local dot = math.abs(hx * other.hx + hy * other.hy)
        local cross = math.abs(hx * other.hy - hy * other.hx)
        return math.min(3.8, 2.3 * cross + 1.0 * dot + (extra or 1.4))
    end
    return 2.6 + ((extra or 1.4) - 1.4)
end

local function otherForwardSpeed(hx, hy, other)
    if other.vx and other.vy then
        return math.max(0, other.vx * hx + other.vy * hy)
    end
    if other.hx and other.hy and other.speed then
        return math.max(0, other.speed * (other.hx * hx + other.hy * hy))
    end
    return 0
end

local function mustYield(position, other, dx, dy)
    if not other.id then return true end
    local cross = position.hx * other.hy - position.hy * other.hx
    if math.abs(cross) < 1e-3 then return other.id < position.id end
    local distance = (dx * other.hy - dy * other.hx) / cross
    local otherDistance = (dx * position.hy - dy * position.hx) / cross
    if distance < 0 then return false end
    if otherDistance < -6 then return false end
    local difference = distance - math.max(0, otherDistance)
    return difference > 0.1 or (math.abs(difference) <= 0.1 and other.id < position.id)
end

local function considerConstraint(state, gap, leaderSpeed, isReal, stopGap, minGap)
    if gap - stopGap < state.gap - state.stopGap then
        state.gap = gap
        state.leaderSpeed = leaderSpeed
        state.isReal = isReal
        state.stopGap = stopGap
        state.minGap = minGap
    end
end

local function signalStop(ghost, nextEdge)
    if not signals then return nil end
    local edge = ghost.edge
    local dist = -ghost.s
    for k = 0, 1 do
        local pe = k == 0 and edge or nextEdge
        if not pe or dist > 60 then break end
        local row = signals[pe.from]
        local list = row and row[pe.to]
        if list then
            for _, sd in ipairs(list) do
                local action = sd.action
                if (action == 1 or action == 2) and sd.pos then
                    local sl = (sd.pos.x - pe.a.x) * pe.dx + (sd.pos.y - pe.a.y) * pe.dy
                    sl = math.max(0, math.min(pe.length, sl))
                    local d = dist + sl - 3.5
                    if d > -1.5 and (action == 2 or d > ghost.speed * ghost.speed / (2 * 4)) then
                        return math.max(0, d)
                    end
                end
            end
        end
        dist = dist + pe.length
    end
    return nil
end

local function trafficLimit(grid, position, desired, reach, state)
    local x, y, hx, hy = position.x, position.y, position.hx, position.hy
    local r = reach + 2
    for ix = math.floor((x - r) / CELL), math.floor((x + r) / CELL) do
        local column = grid[ix]
        if column then
            for iy = math.floor((y - r) / CELL), math.floor((y + r) / CELL) do
                local cell = column[iy]
                if cell then
                    for _, other in ipairs(cell) do
                        if other ~= position then
                            local dx, dy = other.x - x, other.y - y
                            local ahead = dx * hx + dy * hy
                            local isReal = not other.id
                            if not isReal and ahead > -1.0 and ahead <= 0.5 then
                                local lateral = math.abs(dx * hy - dy * hx)
                                if lateral < 2.0 and other.id < position.id then
                                    desired = 0
                                    considerConstraint(state, 0, 0, false, STOP_GAP_GHOST, MIN_GAP_GHOST)
                                end
                            elseif ahead > 0 and ahead < reach then
                                local lateral = math.abs(dx * hy - dy * hx)
                                local dot = other.hx and other.hy and (hx * other.hx + hy * other.hy)
                                local crossing = false
                                if dot and dot > (isReal and -0.35 or -0.3) and dot < (isReal and 0.5 or 0.45) then
                                    if isReal then
                                        if ahead < 28 and lateral < 10 then
                                            local cross = hx * other.hy - hy * other.hx
                                            local otherDist = math.abs(cross) > 1e-3 and ((dx * hy - dy * hx) / cross) or math.huge
                                            if lateral < 5.5 or (otherDist > -5 and otherDist < 20) then
                                                crossing = true
                                            end
                                        end
                                    elseif ahead < 20 and lateral < 5.5 then
                                        crossing = true
                                    end
                                end
                                if crossing and mustYield(position, other, dx, dy) then
                                    desired = 0
                                    considerConstraint(state, ahead, 0, isReal,
                                        isReal and STOP_GAP_REAL or STOP_GAP_GHOST,
                                        isReal and STOP_GAP_REAL or MIN_GAP_GHOST)
                                end
                                -- A stopped crossing ghost still follows the intersection priority.
                                local latLim = isReal and lateralLimit(hx, hy, other, 1.4) or 2.4
                                if lateral < latLim and not (crossing and other.id)
                                    and (isReal or not dot or dot > 0.35 or (other.speed and other.speed < 1.5)) then
                                    local leadSpeed = otherForwardSpeed(hx, hy, other)
                                    considerConstraint(state, ahead, leadSpeed, isReal,
                                        isReal and STOP_GAP_REAL or STOP_GAP_GHOST,
                                        isReal and STOP_GAP_REAL or MIN_GAP_GHOST)
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return desired
end

local function nextEdgeLimit(ghost, occupancy, grid, position, reach, state)
    local nextEdge = ensureNextEdge(ghost)
    local toEnd = ghost.edge.length - ghost.s
    if nextEdge and toEnd < reach then
        local nextLane = math.min(ghost.lane, #nextEdge.lanes)
        local lanes = occupancy[nextEdge]
        local queue = lanes and lanes[nextLane]
        local nextLeader = queue and queue[1]
        if nextLeader and nextLeader ~= ghost then
            local gap = toEnd + nextLeader.s
            considerConstraint(state, gap, nextLeader.speed, false, STOP_GAP_GHOST, MIN_GAP_GHOST)
        end
        local nextReach = reach - toEnd
        local ax, ay = roads.point(nextEdge, 0, nextLane)
        local jx, jy = ghost.edge.b.x, ghost.edge.b.y
        local r = math.max(nextReach, 12) + 2
        for ix = math.floor((jx - r) / CELL), math.floor((jx + r) / CELL) do
            local column = grid[ix]
            if column then
                for iy = math.floor((jy - r) / CELL), math.floor((jy + r) / CELL) do
                    local cell = column[iy]
                    if cell then
                        for _, other in ipairs(cell) do
                            if not other.id then
                                local along = (other.x - ax) * nextEdge.dx + (other.y - ay) * nextEdge.dy
                                if along >= 0 and along < nextReach then
                                    local lat = math.abs((other.x - ax) * nextEdge.dy - (other.y - ay) * nextEdge.dx)
                                    if lat < lateralLimit(nextEdge.dx, nextEdge.dy, other, 1.4) then
                                        considerConstraint(state, toEnd + along,
                                            otherForwardSpeed(nextEdge.dx, nextEdge.dy, other),
                                            true, STOP_GAP_REAL, STOP_GAP_REAL)
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    if ghost.edge.next and #ghost.edge.next >= 2 and toEnd >= 7 and toEnd < 30 then
        local jx, jy = ghost.edge.b.x, ghost.edge.b.y
        local gx, gy, hx, hy = position.x, position.y, position.hx, position.hy
        local r = 12
        for ix = math.floor((jx - r) / CELL), math.floor((jx + r) / CELL) do
            local column = grid[ix]
            if column then
                for iy = math.floor((jy - r) / CELL), math.floor((jy + r) / CELL) do
                    local cell = column[iy]
                    if cell then
                        for _, other in ipairs(cell) do
                            if not other.id then
                                local ahead = (other.x - gx) * hx + (other.y - gy) * hy
                                local dx, dy = other.x - jx, other.y - jy
                                if ahead > 0 and dx * dx + dy * dy < r * r then
                                    considerConstraint(state, math.max(0, toEnd - 7), 0, true, 0, 0)
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return nextEdge
end

local function move(ghost, dt, grid, position, occupancy)
    local v = ghost.speed
    local reach = math.max(LOOK_AHEAD, math.min(MAX_LOOK_AHEAD, 12 + v * 1.8))
    local state = { gap = math.huge, leaderSpeed = 0, isReal = false, stopGap = STOP_GAP_GHOST, minGap = MIN_GAP_GHOST }
    local desired = trafficLimit(grid, position, ghost.edge.speed, reach, state)
    local nextEdge = nextEdgeLimit(ghost, occupancy, grid, position, reach, state)
    local leader = ghost.leader
    if leader then
        considerConstraint(state, leader.s - ghost.s, leader.speed, false, STOP_GAP_GHOST, MIN_GAP_GHOST)
    end
    local sigD = signalStop(ghost, nextEdge)
    if sigD then
        considerConstraint(state, sigD, 0, true, 0, 0)
    end

    local nextSpeed
    if desired <= 0 then
        nextSpeed = math.max(0, v - 10 * dt)
    else
        local targetV = math.max(0.1, desired)
        local accel
        if state.gap == math.huge then
            accel = A_MAX * (1 - (v / targetV) ^ 4)
        else
            local dv = v - state.leaderSpeed
            local sStar = state.stopGap + math.max(0, v * T_HEAD + v * dv / (2 * math.sqrt(A_MAX * B_COMF)))
            local clearance = math.max(0.1, state.gap)
            accel = A_MAX * (1 - (v / targetV) ^ 4 - (sStar / clearance) ^ 2)
            local safeSpeed = math.sqrt(math.max(0, state.leaderSpeed * state.leaderSpeed + 2 * B_COMF * math.max(0, state.gap - state.stopGap)))
            desired = math.min(desired, safeSpeed)
            if state.gap <= state.stopGap then
                desired = 0
                accel = math.min(accel, -10)
            end
        end
        accel = math.max(-10, math.min(A_MAX, accel))
        nextSpeed = math.max(0, v + accel * dt)
        if state.gap < math.huge and state.gap <= state.stopGap and nextSpeed > desired then
            nextSpeed = math.max(0, v - 12 * dt)
        end
    end
    if state.gap < state.minGap and state.leaderSpeed <= 0.5 then
        nextSpeed = 0
    end
    local step = math.min(nextSpeed * dt, math.max(0, state.gap - state.minGap))
    if dt > 0 then ghost.speed = step / dt else ghost.speed = nextSpeed end
    ghost.s = ghost.s + step
    if leader then ghost.s = math.max(0, math.min(ghost.s, leader.s - MIN_GAP_GHOST)) end
    while ghost.s >= ghost.edge.length do
        local edge = ensureNextEdge(ghost)
        if not edge then
            ghost.s, ghost.speed = ghost.edge.length - 0.01, 0
            break
        end
        ghost.s = ghost.s - ghost.edge.length
        ghost.edge, ghost.lane, ghost.nextEdge = edge, math.min(ghost.lane, #edge.lanes), nil
    end
end

local function advance(dt)
    local grid, positions = indexPositions()
    local occupancy = laneOccupancy()
    for _, lanes in pairs(occupancy) do
        for _, queue in pairs(lanes) do
            -- Queue order keeps the leader on its original edge until its follower moves.
            for _, ghost in ipairs(queue) do
                move(ghost, dt, grid, positions[ghost], occupancy)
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
            local clear = d2 >= SPAWN_MIN ^ 2 and d2 > KEEP ^ 2 and d2 < SPAWN ^ 2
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
M.setSignals = function(mapSignals) signals = mapSignals end
M.reset = function() ghosts, foci, obstacles, signals, nextId = {}, {}, {}, nil, 0 end
return M
