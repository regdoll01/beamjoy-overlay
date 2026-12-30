-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local KEEP, SPAWN_MIN, SPAWN, DESPAWN = 120, 140, 340, 420
local MIN_DIST, AGGRESSION = 0, 0.30
local overtakeShare, playerReaction = 0.30, false
local greenWave, laneOffset, mainRoadPriority = true, true, true
local MANUAL_TRIM_PER_FILL = 4
local CELL, LOOK_AHEAD, MAX_LOOK_AHEAD = 25, 36, 72
local STOP_GAP_REAL, STOP_GAP_GHOST, MIN_GAP_GHOST = 7.5, 6.5, 6.0
local DEFAULT_LENGTH, MICRO_OFFSET = 4.6, 0.18
local MIN_REV_OFFSET = 1.3 -- Same centerline margin as ghostTrafficRoads.
local A_MAX, B_COMF, T_HEAD = 2.5, 3.0, 1.1
local LAT_ACC = 3.0
local STOP_SIGN_WAIT, STUCK_TIME = 1.2, 45
local YIELD_TIMEOUT, FORCE_GO_TIME = 10, 3
local RETURN_WAIT, BRAKE_HOLD = 5, 0.4
local LANE_CHANGE_MARGIN, LANE_CHANGE_SETTLED = 30, 0.18
local ghosts, foci, obstacles, signals, nextId = {}, {}, {}, nil, 0
local configWeights, totalWeight = { 1 }, 1
local configLengths, maxLength = {}, DEFAULT_LENGTH
local cycleGrid, cyclePositions, cycleOccupancy, cycleBuckets, cycleReservations
local moveState = { gap = math.huge, leaderSpeed = 0, isReal = false, stopGap = STOP_GAP_GHOST, minGap = MIN_GAP_GHOST }

local function hash01(id, salt)
    return (id * 0.6180339887 + salt * 0.3819660113) % 1
end

local function setCatalog(catalog)
    configWeights, totalWeight = {}, 0
    configLengths, maxLength = {}, DEFAULT_LENGTH
    for i, entry in ipairs(catalog or {}) do
        local weight = entry.weight
        totalWeight = totalWeight + ((type(weight) == "number" and weight > 0 and weight < math.huge) and weight or 1)
        configWeights[i] = totalWeight
        local length = entry.length
        if type(length) == "number" and length > 0 and length < math.huge then
            configLengths[i] = length
            maxLength = math.max(maxLength, length)
        end
    end
    if totalWeight == 0 then configWeights, totalWeight = { 1 }, 1 end
end

local function vehicleLength(ghost)
    return configLengths[ghost.cfgIdx] or DEFAULT_LENGTH
end

local function extraGap(length, otherLength)
    return math.max(0, length * 0.5 + otherLength * 0.5 - DEFAULT_LENGTH)
end

local function chooseConfig(id)
    local roll = hash01(id, 19) * totalWeight
    for index, upper in ipairs(configWeights) do
        if roll < upper then return index end
    end
    return 1
end

local function edgePointLat(edge, distance, lateral)
    if roads.pointLat then
        return roads.pointLat(edge, distance, lateral)
    end
    local t = edge.length > 0 and (distance / edge.length) or 0
    if t < 0 then t = 0 elseif t > 1 then t = 1 end
    return edge.a.x + edge.dx * distance + edge.dy * lateral,
        edge.a.y + edge.dy * distance - edge.dx * lateral,
        edge.a.z + (edge.b.z - edge.a.z) * t
end

local function edgeLaneLat(edge, distance, lane)
    if roads.laneLat then
        return roads.laneLat(edge, distance, lane)
    end
    local idx = math.max(1, math.min(lane, #edge.lanes))
    return edge.lanes[idx]
end

local function targetLat(ghost, lane)
    local edge = ghost.edge
    lane = lane or ghost.lane
    local center = edgeLaneLat(edge, ghost.s, lane)
    if not laneOffset then return center end
    local widths = edge._microWidths
    if not widths then widths = {}; edge._microWidths = widths end
    local width = widths[lane]
    if not width then
        -- Use the narrow end, where edge.lanes is sampled, to bound the offset along the whole edge.
        local lanes = edge.lanes
        local halfRoad = math.min(edge.rA or 3.5, edge.rB or edge.rA or 3.5)
        width = math.max(0, math.min(MICRO_OFFSET, halfRoad - math.abs(lanes[lane])))
        if lanes[lane - 1] then width = math.min(width, (lanes[lane - 1] - lanes[lane]) * 0.5) end
        if lanes[lane + 1] then width = math.min(width, (lanes[lane] - lanes[lane + 1]) * 0.5) end
        widths[lane] = width
    end
    local offset = math.max(-width, math.min(width, ghost.microOffset))
    if edge.rev then
        -- Keep the side chosen by ghostTrafficRoads, including lanes already clamped to the centerline margin.
        if center >= 0 then return math.max(MIN_REV_OFFSET, center + offset) end
        return math.min(-MIN_REV_OFFSET, center + offset)
    end
    return center + offset
end

local function actualLat(edge, s, lane, x, y)
    local cx, cy = edgePointLat(edge, s, 0)
    local lat = (x - cx) * edge.dy - (y - cy) * edge.dx
    local maxHalf = math.max(edge.rA or 0, edge.rB or 0, 4, math.abs(edgeLaneLat(edge, s, lane)) + 2)
    return math.max(-maxHalf, math.min(maxHalf, lat))
end

local function applyDriverProfile(id, ghost)
    ghost.id = id
    ghost.v0mul = 0.80 + hash01(id, 1) * 0.40
    ghost.s0 = STOP_GAP_GHOST * (0.85 + hash01(id, 2) * 0.35)
    ghost.tHead = T_HEAD * (0.80 + hash01(id, 3) * 0.50)
    ghost.aMax = A_MAX * (0.78 + hash01(id, 4) * 0.44)
    ghost.microOffset = (2 * hash01(id, 5) - 1) * MICRO_OFFSET
    ghost.reactionTime = 0.20 + hash01(id, 6) * 0.35
    ghost.stillT = 0
    ghost.edgeVisit = 0
    ghost.latV = 0
    return ghost
end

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

local function project(id, x, y, yaw, speed, cfgIdx, radius)
    local angle = math.rad(yaw)
    local px, py = x / 10, y / 10
    local edge, s, lane = roads.closest(px, py, math.sin(angle), math.cos(angle), radius)
    if edge then
        local ghost = applyDriverProfile(id, { edge = edge, s = s, lane = lane, speed = speed / 10,
            cfgIdx = cfgIdx and cfgIdx >= 1 and cfgIdx or 1, plan = {} })
        ghost.lat = actualLat(edge, s, lane, px, py)
        return ghost
    end
end

local function restore(rows)
    ghosts, nextId = {}, 0
    cycleGrid, cyclePositions, cycleOccupancy, cycleBuckets, cycleReservations = nil, nil, nil, nil, nil
    for _, row in ipairs(rows or {}) do
        local id = row[1]
        ghosts[id] = project(id, row[2], row[3], row[4], row[5], row[6], 25)
        nextId = math.max(nextId, id)
    end
end

local function laneOccupancy()
    -- Movement queues keep their original membership throughout a slice cycle.
    -- Reservations add target-lane occupancy without scheduling another move.
    local occupancy, reservations = {}, {}
    for _, ghost in pairs(ghosts) do
        if not ghost.paused then
            local lanes = occupancy[ghost.edge] or {}
            occupancy[ghost.edge] = lanes
            local queue = lanes[ghost.lane] or {}
            lanes[ghost.lane] = queue
            table.insert(queue, ghost)
            if ghost.laneChange then
                local targets = reservations[ghost.edge] or {}
                reservations[ghost.edge] = targets
                targets[ghost] = ghost.laneChange.lane
            end
        end
    end
    for _, lanes in pairs(occupancy) do
        for _, queue in pairs(lanes) do
            table.sort(queue, function(a, b) return a.s < b.s end)
            for i, ghost in ipairs(queue) do ghost.leader = queue[i + 1] end
        end
    end
    return occupancy, reservations
end

local function pickNext(edge)
    local best, score
    for _, candidate in ipairs(edge.next or {}) do
        if candidate ~= edge.rev and candidate.to ~= edge.from then
            local alignment = edge.dx * candidate.dx + edge.dy * candidate.dy
            local weight
            if mainRoadPriority then
                local roadClass = math.min(1, candidate.speed / edge.speed)
                weight = alignment * 0.65 + roadClass * 0.65 + math.random() * 1.5
            else
                weight = alignment + math.random() * 1.4
            end
            if not score or weight > score then best, score = candidate, weight end
        end
    end
    return best
end

local function turnAngle(e, n)
    local c = e.dx * n.dx + e.dy * n.dy
    if c > 1 then c = 1 elseif c < -1 then c = -1 end
    return math.acos(c)
end

local function blendDist(e, n)
    if not n or e.length <= 0 or n.length <= 0 then return 0 end
    local cache = e._bd
    if not cache then cache = {}; e._bd = cache end
    local d = cache[n]
    if not d then
        local ang = turnAngle(e, n)
        local dmax = 7 / math.max(ang, 0.23)
        if dmax < 6 then dmax = 6 end
        d = math.min(dmax, e.length * 0.45, n.length * 0.45)
        cache[n] = d
    end
    return d
end

local function bendV2(e, n)
    if not n then return false end
    local cache = e._bv
    if not cache then cache = {}; e._bv = cache end
    local v2 = cache[n]
    if v2 == nil then
        v2 = false
        local ang = turnAngle(e, n)
        if ang > 0.12 then
            local rad = math.max(3, blendDist(e, n) / math.tan(ang * 0.5))
            local vb = math.sqrt(LAT_ACC * rad)
            v2 = vb * vb
        end
        cache[n] = v2
    end
    return v2
end

local function ghostPose(ghost)
    local e, s, lane = ghost.edge, ghost.s, ghost.lane
    local lat = ghost.lat ~= nil and ghost.lat or edgeLaneLat(e, s, lane)
    local pe, pf, ps
    local nextEdge = ghost.nextEdge
    local prevEdge = ghost.prevEdge
    local dNext = nextEdge and blendDist(e, nextEdge) or 0
    local dPrev = prevEdge and blendDist(prevEdge, e) or 0
    if nextEdge and dNext > 0 and s > e.length - dNext then
        pe, pf, ps = e, nextEdge, s - (e.length - dNext)
    elseif prevEdge and dPrev > 0 and s < dPrev then
        pe, pf, ps = prevEdge, e, s + dPrev
    end
    if pe then
        local d = blendDist(pe, pf)
        if d > 0 then
            local cx0, cy0 = edgePointLat(pe, pe.length - d, 0)
            local cx3, cy3 = edgePointLat(pf, d, 0)
            -- Centerline cubic Bezier (h = 2d/3) keeps heading monotonic and |dB_center/ds| == 1 at both ends.
            local h = (2 * d) / 3
            local cx1, cy1 = cx0 + pe.dx * h, cy0 + pe.dy * h
            local cx2, cy2 = cx3 - pf.dx * h, cy3 - pf.dy * h
            local t = ps / (2 * d)
            if t < 0 then t = 0 elseif t > 1 then t = 1 end
            local u = 1 - t
            local bx = u * u * u * cx0 + 3 * u * u * t * cx1 + 3 * u * t * t * cx2 + t * t * t * cx3
            local by = u * u * u * cy0 + 3 * u * u * t * cy1 + 3 * u * t * t * cy2 + t * t * t * cy3
            local sx = 3 * u * u * (cx1 - cx0) + 6 * u * t * (cx2 - cx1) + 3 * t * t * (cx3 - cx2)
            local sy = 3 * u * u * (cy1 - cy0) + 6 * u * t * (cy2 - cy1) + 3 * t * t * (cy3 - cy2)
            local l = math.sqrt(sx * sx + sy * sy)
            if l < 1e-4 then sx, sy = e.dx, e.dy else sx, sy = sx / l, sy / l end
            return bx + sy * lat, by - sx * lat, sx, sy
        end
    end
    local x, y = edgePointLat(e, s, lat)
    return x, y, e.dx, e.dy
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
            local x, y, hx, hy = ghostPose(ghost)
            local position = { id = id, x = x, y = y, hx = hx, hy = hy, speed = ghost.speed, s = ghost.s }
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
        ghost.plan = {}
        return nil
    end
    local plan = ghost.plan
    if not plan then
        plan = {}
        ghost.plan = plan
    end
    if ghost.nextEdge then
        local valid = false
        for _, candidate in ipairs(nextList) do
            if candidate == ghost.nextEdge then valid = true; break end
        end
        if valid then
            if plan[1] ~= ghost.nextEdge then plan[1] = ghost.nextEdge end
        else
            ghost.nextEdge = nil
            plan = {}
            ghost.plan = plan
        end
    end
    while #plan < 3 do
        local last = plan[#plan] or ghost.edge
        if not last.next or #last.next == 0 then break end
        local n = pickNext(last)
        if not n then break end
        plan[#plan + 1] = n
    end
    ghost.nextEdge = plan[1]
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

local function forwardVelocity(other)
    local speed = otherForwardSpeed(other.hx, other.hy, other)
    if speed <= 1.5 then return end
    if other.vx and other.vy then return other.vx, other.vy end
    return speed * other.hx, speed * other.hy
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

local function considerConstraint(state, gap, leaderSpeed, isReal, stopGap, minGap, otherGhost, yielding)
    if gap - stopGap < state.gap - state.stopGap then
        state.gap = gap
        state.leaderSpeed = leaderSpeed
        state.isReal = isReal
        state.stopGap = stopGap
        state.minGap = minGap
        state.otherGhost, state.yielding = otherGhost, yielding
    end
end

local function considerGhostConstraint(state, gap, leaderSpeed, ghost, other, yielding)
    local extra = maxLength > DEFAULT_LENGTH and extraGap(vehicleLength(ghost), vehicleLength(other)) or 0
    considerConstraint(state, gap, leaderSpeed, false, STOP_GAP_GHOST + extra, MIN_GAP_GHOST + extra, other, yielding)
    return MIN_GAP_GHOST + extra
end

local function readXY(p)
    return p.x, p.y
end

-- BeamNG returns signal positions as vec3 userdata (LuaJIT cdata), not as plain tables.
local function hasXY(p)
    if type(p) == "table" then return type(p.x) == "number" and type(p.y) == "number" end
    if type(p) == "cdata" then
        local ok, x, y = pcall(readXY, p)
        return ok and type(x) == "number" and type(y) == "number"
    end
    return false
end

local function getSignalList(from, to)
    local row = signals[from]
    return row and row[to]
end

local function sameSignal(mark, sign, edge, visit)
    return mark and mark.sign == sign and mark.edge == edge and mark.visit == visit
end

local function signalStop(ghost, nextEdge, dt)
    local waiting = ghost.signWaiting
    ghost.signWaiting = nil
    if type(signals) ~= "table" then
        return
    end
    local baseVisit = ghost.edgeVisit or 0
    local plan = ghost.plan
    local dist = -ghost.s
    local count = (plan and #plan > 0) and #plan or (nextEdge and 1 or 0)
    for k = 0, count do
        local pe = k == 0 and ghost.edge or ((plan and plan[k]) or nextEdge)
        if not pe or dist > 60 then break end
        local visit = baseVisit + k
        local ok, list = pcall(getSignalList, pe.from, pe.to)
        if ok and type(list) == "table" then
            for _, sd in ipairs(list) do
                if type(sd) == "table" then
                    local action = sd.action
                    if (action == 1 or action == 2 or action == 3) and hasXY(sd.pos) then
                        local sl = (sd.pos.x - pe.a.x) * pe.dx + (sd.pos.y - pe.a.y) * pe.dy
                        sl = math.max(0, math.min(pe.length, sl))
                        local d = dist + sl - 3.5
                        if d > -1.5 then
                            if action == 3 then
                                if not sameSignal(ghost.signDone, sd, pe, visit) then
                                    if ghost.speed >= 0.3 or d >= 3 then return math.max(0, d), "stop" end
                                    if not sameSignal(waiting, sd, pe, visit) then
                                        waiting = { sign = sd, edge = pe, visit = visit, elapsed = 0 }
                                    end
                                    if waiting.elapsed + 1e-9 < STOP_SIGN_WAIT then
                                        waiting.elapsed = waiting.elapsed + dt
                                        ghost.signWaiting = waiting
                                        return math.max(0, d), "stop"
                                    end
                                    ghost.signDone = waiting
                                end
                            elseif not sameSignal(ghost.sigGo, sd, pe, visit) then
                                local braking = action == 1 and B_COMF * 1.3 or 6
                                if ghost.speed < 0.3 or d >= ghost.speed ^ 2 / (2 * braking) then
                                    return math.max(0, d), action == 2 and "red" or "yellow"
                                end
                                ghost.sigGo = { sign = sd, edge = pe, visit = visit }
                            end
                        end
                    end
                end
            end
        end
        dist = dist + pe.length
    end
end

local function inIntersection(dx, dy, edge)
    return dx * dx + dy * dy < ((edge.rB or 3.5) + 1.5) ^ 2
end

local function slotGap(distance, ownSpeed, otherSpeed, clearance)
    local closing = distance >= 0 and ownSpeed - otherSpeed or otherSpeed - ownSpeed
    return clearance + math.max(0, closing) * 2
end

local function laneSlot(ghost, lane, occupancy, reservations, positions, ignore)
    local edge, front, rear, frontGap, rearGap = ghost.edge, nil, nil, math.huge, -math.huge
    local function visit(other)
        if other == ghost or other == ignore or ghosts[other.id] ~= other or other.paused then return end
        local s = other.edge == edge and other.s or positions[other].s
        local gap = s - ghost.s
        if gap >= 0 and gap < frontGap then front, frontGap = other, gap end
        if gap < 0 and gap > rearGap then rear, rearGap = other, gap end
    end
    local lanes = occupancy[edge]
    for _, other in ipairs(lanes and lanes[lane] or {}) do visit(other) end
    for other, target in pairs(reservations[edge] or {}) do
        if target == lane then visit(other) end
    end
    local length = vehicleLength(ghost)
    local frontClear = not front or frontGap >= slotGap(frontGap, ghost.speed, front.speed,
        STOP_GAP_GHOST + extraGap(length, vehicleLength(front)))
    local rearClear = not rear or -rearGap >= slotGap(rearGap, ghost.speed, rear.speed,
        STOP_GAP_GHOST + extraGap(length, vehicleLength(rear)))
    return frontClear and rearClear, front, frontGap
end

local function laneOptions(ghost, position, nextEdge, leader, desired, occupancy, reservations, positions)
    local e, lane, v = ghost.edge, ghost.lane, ghost.speed
    if #e.lanes < 2 or e.length < 100 or v < 6 or ghost.s < LANE_CHANGE_MARGIN
        or ghost.forceGo or ghost.stoppedForRed or ghost.greenWait
        or (nextEdge and (#nextEdge.lanes < #e.lanes or turnAngle(e, nextEdge) > 0.12)) then return end
    if ghost.prevEdge and ghost.s < blendDist(ghost.prevEdge, e) then return end
    local home = ghost.homeLane
    if home then
        if ghost.returnWait > 0 or (ghost.passedGhost and ghost.passedGhost.edge == e
            and ghost.passedGhost.s >= ghost.s and ghosts[ghost.passedGhost.id] == ghost.passedGhost) then return end
    else
        if hash01(position.id, 23) >= overtakeShare or not leader or leader.edge ~= e or
            v - leader.speed < 2 or desired - leader.speed < 2 or
            leader.s - ghost.s > math.min(38, v * 2.5) or leader.s - ghost.s < 0 then return end
        local nextLeader = leader.leader
        if nextLeader and nextLeader.edge == e and nextLeader.s - leader.s <
            3 * STOP_GAP_GHOST + extraGap(vehicleLength(ghost), vehicleLength(leader)) then return end
    end
    local slots = {}
    for _, target in ipairs(home and { home } or { lane + 1, lane - 1 }) do
        if e.lanes[target] then
            local lat = targetLat(ghost, target)
            local width = math.abs(lat - targetLat(ghost))
            local sameDirection = true
            -- The lane layout can interleave directions on the same road.
            if e.rev then
                local low, high = math.min(e.lanes[lane], e.lanes[target]), math.max(e.lanes[lane], e.lanes[target])
                for _, opposite in ipairs(e.rev.lanes) do
                    if -opposite > low - 1.2 and -opposite < high + 1.2 then sameDirection = false; break end
                end
            end
            -- Leave room for the lateral acceleration and the settling phase before the junction.
            local duration = width / math.min(1.8, 0.12 * v) + 2.5
            if sameDirection and math.abs(e.lanes[target] - e.lanes[lane]) >= 2.5
                and (not nextEdge or math.abs(nextEdge.lanes[target] - nextEdge.lanes[lane]) >= 2.5)
                and e.length - ghost.s > LANE_CHANGE_MARGIN + math.max(v, desired) * duration
                and laneSlot(ghost, target, occupancy, reservations, positions) then
                slots[#slots + 1] = { lane = target, lat = lat }
            end
        end
    end
    return slots
end

local function checkRealSlot(slot, ghost, other)
    local edge = ghost.edge
    local along = (other.x - edge.a.x) * edge.dx + (other.y - edge.a.y) * edge.dy
    local lateral = (other.x - edge.a.x) * edge.dy - (other.y - edge.a.y) * edge.dx
    local delta = along - ghost.s
    local vx, vy = 0, 0
    if other.hx and other.hy then
        local ox, oy = forwardVelocity(other)
        if ox then vx, vy = ox, oy end
    end
    local alongSpeed = vx * edge.dx + vy * edge.dy
    local latSpeed = vx * edge.dy - vy * edge.dx
    local width = lateralLimit(edge.dx, edge.dy, other, 1.4)
    local offset = lateral - slot.lat
    local eta = 0
    if math.abs(offset) >= width and math.abs(latSpeed) > 1e-3 then
        eta = (offset - (offset > 0 and width or -width)) / -latSpeed
        if eta <= 0 or eta > 2 then return end
        offset = offset + eta * latSpeed
    end
    local gap = delta + eta * (alongSpeed - ghost.speed)
    local clearance = STOP_GAP_REAL + extraGap(vehicleLength(ghost), other.length or DEFAULT_LENGTH)
    if math.abs(offset) <= width + 1e-6 and math.abs(gap) < slotGap(gap, ghost.speed, alongSpeed, clearance) then
        slot.blocked = true
        if delta >= 0 and (not slot.realGap or delta < slot.realGap) then
            slot.realGap, slot.realSpeed = delta, math.max(0, alongSpeed)
        end
    end
end

local function crossingReaction(position, other, dx, dy, speed)
    if not other.playerId or type(other.hx) ~= "number" or type(other.hy) ~= "number" then return 0 end
    local hx, hy = position.hx, position.hy
    local headingLength = other.hx ^ 2 + other.hy ^ 2
    if not (headingLength > 0.5 and headingLength < 1.5) or hx * other.hx + hy * other.hy <= -0.35 then return 0 end
    if not (type(other.speed) == "number" and other.speed > 1.5 and other.speed < math.huge) then return 0 end
    local vx, vy = forwardVelocity(other)
    if not vx or not (vx ^ 2 + vy ^ 2 < math.huge) or vx * other.hx + vy * other.hy <= 1.5 then return 0 end
    local lateral, lateralSpeed = dx * hy - dy * hx, vx * hy - vy * hx
    if lateral * lateralSpeed >= 0 or math.abs(lateralSpeed) < 0.8 then return 0 end
    local closing = speed - (vx * hx + vy * hy)
    if closing < 2 then return 0 end
    local ttc = (dx * hx + dy * hy) / closing
    -- Compare the two arrival times in the ghost's corridor, allowing for vehicle size.
    local crossingTime = -lateral / lateralSpeed
    if ttc <= 0 or ttc >= 3 or math.abs(ttc - crossingTime) > 0.35 + 2.4 / math.abs(lateralSpeed) then return 0 end
    return math.min(5, 2 * (3 - ttc))
end

local function trafficLimit(grid, position, reach, state, cachedPositions, ghost, slots)
    local x, y, hx, hy = position.x, position.y, position.hx, position.hy
    local crossingReach = math.min(reach, math.max(20, ghost.speed ^ 2 / (2 * B_COMF) + ghost.s0))
    local edge, forceGo = ghost.edge, ghost.forceGo
    local r = (slots and #slots > 0 and MAX_LOOK_AHEAD or reach) + 2
    for ix = math.floor((x - r) / CELL), math.floor((x + r) / CELL) do
        local column = grid[ix]
        if column then
            for iy = math.floor((y - r) / CELL), math.floor((y + r) / CELL) do
                local cell = column[iy]
                if cell then
                    for _, other in ipairs(cell) do
                        local live = cachedPositions and other.id and ghosts[other.id]
                        if other ~= position and (not cachedPositions or not other.id
                            or (live and not live.paused and cachedPositions[live] == other)) then
                            local dx, dy = other.x - x, other.y - y
                            local ahead = dx * hx + dy * hy
                            local isReal = not other.id
                            if isReal and slots then
                                for _, slot in ipairs(slots) do checkRealSlot(slot, ghost, other) end
                            end
                            if playerReaction and isReal and ahead > 0 and ahead < reach then
                                state.reaction = math.max(state.reaction, crossingReaction(position, other, dx, dy, ghost.speed))
                            end
                            if not isReal and ahead > -1.0 and ahead <= 0.5 then
                                local lateral = math.abs(dx * hy - dy * hx)
                                if lateral < 2.0 and other.id < position.id and not forceGo then
                                    considerGhostConstraint(state, math.max(0, ahead), 0, ghost, ghosts[other.id], true)
                                end
                            elseif ahead > 0 and ahead < reach then
                                local lateral = math.abs(dx * hy - dy * hx)
                                local dot = other.hx and other.hy and (hx * other.hx + hy * other.hy)
                                local crossing = false
                                if dot and dot > (isReal and -0.35 or -0.3) and dot < (isReal and 0.5 or 0.45) then
                                    if isReal then
                                        if ahead < 28 and lateral < 20 then
                                            crossing = inIntersection(other.x - edge.b.x, other.y - edge.b.y, edge)
                                            if not crossing then
                                                local vx, vy = forwardVelocity(other)
                                                local cross = vx and (hx * vy - hy * vx)
                                                if cross and math.abs(cross) > 1e-3 then
                                                    local eta = (dx * hy - dy * hx) / cross
                                                    local conflict = ahead + eta * (vx * hx + vy * hy)
                                                    crossing = eta > 0 and eta <= 4 and conflict > 0 and conflict < reach
                                                end
                                            end
                                        end
                                    elseif ahead < crossingReach and lateral < 5.5 then
                                        crossing = true
                                    end
                                end
                                if crossing and (isReal or not forceGo) and mustYield(position, other, dx, dy) then
                                    if isReal then
                                        considerConstraint(state, ahead, 0, true, STOP_GAP_REAL, STOP_GAP_REAL, nil, true)
                                    else
                                        considerGhostConstraint(state, ahead, 0, ghost, ghosts[other.id], true)
                                    end
                                end
                                -- A stopped crossing ghost still follows the intersection priority.
                                local latLim = isReal and lateralLimit(hx, hy, other, 1.4) or 2.4
                                if lateral < latLim and not (crossing and other.id)
                                    and (isReal or not dot or dot > 0.35 or (other.speed and other.speed < 1.5)) then
                                    local leadSpeed = otherForwardSpeed(hx, hy, other)
                                    if isReal then
                                        considerConstraint(state, ahead, leadSpeed, true, STOP_GAP_REAL, STOP_GAP_REAL)
                                    else
                                        considerGhostConstraint(state, ahead, leadSpeed, ghost, ghosts[other.id])
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
end

local function nextEdgeLimit(ghost, nextEdge, occupancy, grid, position, reach, state, cachedPositions)
    local toEnd = ghost.edge.length - ghost.s
    if nextEdge and toEnd < reach then
        local nextLane = math.min(ghost.lane, #nextEdge.lanes)
        local lanes = occupancy[nextEdge]
        local queue = lanes and lanes[nextLane]
        local nextLeader = queue and queue[1]
        if queue and cachedPositions then
            nextLeader = nil
            for _, candidate in ipairs(queue) do
                if ghosts[cachedPositions[candidate].id] == candidate and not candidate.paused
                    and candidate.edge == nextEdge then
                    nextLeader = candidate
                    break
                end
            end
        end
        if nextLeader and nextLeader ~= ghost then
            local gap = toEnd + nextLeader.s
            considerGhostConstraint(state, gap, nextLeader.speed, ghost, nextLeader)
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
    if ghost.edge.next and #ghost.edge.next >= 2 and toEnd >= 6.8 and toEnd < 30 then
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
                                    local blocks = inIntersection(dx, dy, ghost.edge)
                                    if not blocks and other.hx and other.hy then
                                        local vx, vy = forwardVelocity(other)
                                        if vx then
                                            local eta = -(dx * vx + dy * vy) / (vx * vx + vy * vy)
                                            blocks = eta > 0 and eta <= 4
                                                and inIntersection(dx + eta * vx, dy + eta * vy, ghost.edge)
                                        end
                                    end
                                    if blocks then
                                        considerConstraint(state, math.max(0, toEnd - 7), 0, true, 0, 0, nil, true)
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
end

local function move(ghost, dt, grid, position, occupancy, cachedPositions, reservations, positions)
    local state = moveState
    state.gap, state.leaderSpeed, state.isReal = math.huge, 0, false
    state.stopGap, state.minGap = STOP_GAP_GHOST, MIN_GAP_GHOST
    state.otherGhost, state.yielding, state.reaction = nil, nil, 0
    local v = ghost.speed
    local reach = math.max(LOOK_AHEAD, math.min(MAX_LOOK_AHEAD, 12 + v * 1.8))
    local desired = ghost.edge.speed * (ghost.v0mul or 1) * (0.85 + 0.5 * AGGRESSION)
    local nextEdge = ensureNextEdge(ghost)
    local leader = ghost.leader
    local change = ghost.laneChange
    local sigD, sigKind = signalStop(ghost, nextEdge, dt)
    local signalZone = sigD and sigD < math.max(reach, v * 4)
    local slots
    if change then
        slots = { { lane = change.lane, lat = targetLat(ghost, change.lane) } }
    elseif overtakeShare > 0 and not signalZone then
        slots = laneOptions(ghost, position, nextEdge, leader, desired, occupancy, reservations, positions)
    end
    trafficLimit(grid, position, reach, state, cachedPositions, ghost, slots)
    nextEdgeLimit(ghost, nextEdge, occupancy, grid, position, reach, state, cachedPositions)
    if state.reaction > 0 and state.reaction >= (ghost.reaction or 0) then
        ghost.reaction, ghost.reactionPeak = state.reaction, state.reaction
    elseif ghost.reaction then
        ghost.reaction = playerReaction and math.max(state.reaction, ghost.reaction - ghost.reactionPeak * dt) or nil
        if ghost.reaction == 0 then ghost.reaction, ghost.reactionPeak = nil, nil end
    end
    local isBend = false
    if desired > 0 and ghost.plan then
        local prevE, dist = ghost.edge, ghost.edge.length - ghost.s
        for k = 1, #ghost.plan do
            if dist > 150 then break end
            local n = ghost.plan[k]
            local vb2 = bendV2(prevE, n)
            if vb2 then
                local vAllowed = math.sqrt(vb2 + 2 * B_COMF * math.max(0, dist - 3))
                if vAllowed < desired then
                    desired = vAllowed
                    isBend = true
                end
            end
            dist = dist + n.length
            prevE = n
        end
    end
    desired = math.max(0, desired - (ghost.reaction or 0))
    local leaderS, leaderMinGap
    if leader then
        -- A leader that just crossed the boundary has an s measured on its new edge.
        leaderS = cachedPositions and leader.edge ~= ghost.edge and cachedPositions[leader].s or leader.s
        leaderMinGap = considerGhostConstraint(state, leaderS - ghost.s, leader.speed, ghost, leader)
    end
    if ghost.homeLane and ghost.homeLane ~= ghost.lane then
        -- A driver waiting to return can pass its original leader only.
        local _, nextLeader, gap = laneSlot(ghost, ghost.homeLane, occupancy, reservations, positions, ghost.passedGhost)
        if nextLeader and gap < reach then considerGhostConstraint(state, gap, nextLeader.speed, ghost, nextLeader) end
    end
    local targets = reservations[ghost.edge]
    if targets then
        for other, target in pairs(targets) do
            if target == ghost.lane and other ~= ghost and ghosts[other.id] == other and not other.paused then
                local s = other.edge == ghost.edge and other.s or positions[other].s
                if s >= ghost.s then considerGhostConstraint(state, s - ghost.s, other.speed, ghost, other) end
            end
        end
    end
    local holdLat = false
    if change then
        local slot = slots[1]
        local clear, front, gap = laneSlot(ghost, change.lane, occupancy, reservations, positions)
        local blocked = not clear or slot.blocked
        local source = targetLat(ghost)
        if not change.cancelled and (blocked or signalZone or state.yielding) then
            local nearSource = math.abs(ghost.lat - source) < math.abs(ghost.lat - slot.lat)
            if nearSource or laneSlot(ghost, ghost.lane, occupancy, reservations, positions) then
                change.cancelled = true
            end
        end
        holdLat = blocked and not change.cancelled
        if front then considerGhostConstraint(state, gap, front.speed, ghost, front) end
        if slot.realGap then considerConstraint(state, slot.realGap, slot.realSpeed, true, STOP_GAP_REAL, STOP_GAP_REAL) end
        if holdLat then desired = math.min(desired, math.max(0, v - 2)) end
        local toEnd = ghost.edge.length - ghost.s
        if toEnd < LANE_CHANGE_MARGIN then considerConstraint(state, toEnd, 0, true, 1, 1) end
    elseif slots and not state.yielding and not (state.isReal and state.gap < reach) then
        for _, slot in ipairs(slots) do
            if not slot.blocked then
                change = { lane = slot.lane, returning = ghost.homeLane ~= nil }
                ghost.laneChange = change
                if not change.returning then ghost.homeLane, ghost.passedGhost = ghost.lane, leader end
                targets = targets or {}
                reservations[ghost.edge] = targets
                targets[ghost] = slot.lane
                break
            end
        end
    end
    if sigD then
        considerConstraint(state, sigD, 0, true, 0, 0)
        ghost.greenWait = nil
    elseif greenWave and ghost.stoppedForRed and v < 0.3 then
        local stoppedLeader = (leader and leader.speed < 0.3) or (state.otherGhost and state.leaderSpeed < 0.3)
        ghost.greenWait = ghost.reactionTime + (stoppedLeader and 0.20 or 0)
    end
    local reacting = ghost.greenWait ~= nil
    if reacting then
        desired = 0
        ghost.greenWait = ghost.greenWait - dt
        if ghost.greenWait <= 0 then ghost.greenWait = nil end
    end
    local stopGap = state.isReal and state.stopGap or (ghost.s0 + (state.stopGap - STOP_GAP_GHOST))

    local aMax = ghost.aMax or A_MAX
    local tHead = ghost.tHead or T_HEAD
    local nextSpeed
    if desired <= 0 then
        nextSpeed = math.max(0, v - 10 * dt)
    else
        local targetV = math.max(0.1, desired)
        local minAccel = (isBend and state.gap == math.huge) and -3.5 or -10
        local accel
        if state.gap == math.huge then
            accel = aMax * (1 - (v / targetV) ^ 4)
        else
            local dv = v - state.leaderSpeed
            local sStar = stopGap + math.max(0, v * tHead + v * dv / (2 * math.sqrt(aMax * B_COMF)))
            local clearance = math.max(0.1, state.gap)
            accel = aMax * (1 - (v / targetV) ^ 4 - (sStar / clearance) ^ 2)
            local safeSpeed = math.sqrt(math.max(0, state.leaderSpeed * state.leaderSpeed + 2 * B_COMF * math.max(0, state.gap - stopGap)))
            desired = math.min(desired, safeSpeed)
            if state.gap <= stopGap or (stopGap == 0 and state.gap <= 0.15 and state.leaderSpeed <= 0.1) then
                desired = 0
                accel = math.min(accel, -10)
            elseif state.yielding then
                -- Limit IDM's early braking to the deceleration needed to reach the stop gap.
                minAccel = math.max(minAccel, -math.max(B_COMF, v * v / (2 * (state.gap - stopGap))))
            end
        end
        accel = math.max(minAccel, math.min(aMax, accel))
        nextSpeed = math.max(0, v + accel * dt)
        if state.gap < math.huge and state.gap <= stopGap and nextSpeed > desired then
            nextSpeed = math.max(0, v - 12 * dt)
        end
    end
    if state.gap < state.minGap and state.leaderSpeed <= 0.5 then
        nextSpeed = 0
    end
    local step = math.min(nextSpeed * dt, math.max(0, state.gap - state.minGap))
    if leaderS then step = math.max(0, math.min(step, leaderS - leaderMinGap - ghost.s)) end
    if change then step = math.min(step, math.max(0, ghost.edge.length - ghost.s - 1)) end
    if dt > 0 then ghost.speed = step / dt else ghost.speed = nextSpeed end
    ghost.s = ghost.s + step
    while ghost.s >= ghost.edge.length do
        local edge = ensureNextEdge(ghost)
        if not edge then
            ghost.s, ghost.speed = ghost.edge.length - 0.01, 0
            break
        end
        ghost.s = ghost.s - ghost.edge.length
        ghost.prevEdge = ghost.edge
        ghost.edge, ghost.lane = edge, math.min(ghost.lane, #edge.lanes)
        if ghost.homeLane and (ghost.homeLane > #edge.lanes or ghost.homeLane == ghost.lane) then
            ghost.homeLane, ghost.passedGhost = nil, nil
        end
        ghost.edgeVisit = (ghost.edgeVisit or 0) + 1
        if ghost.signDone and ghost.signDone.visit < ghost.edgeVisit then
            ghost.signDone = nil
        end
        if ghost.sigGo and ghost.sigGo.visit < ghost.edgeVisit then ghost.sigGo = nil end
        if ghost.signWaiting and ghost.signWaiting.visit < ghost.edgeVisit then ghost.signWaiting = nil end
        if ghost.plan then table.remove(ghost.plan, 1) end
        ghost.nextEdge = nil
        ensureNextEdge(ghost)
    end
    if ghost.speed >= 0.3 then ghost.signWaiting = nil end
    local blocker = state.otherGhost
    ghost.stoppedForRed = sigKind == "red" and ghost.speed < 0.3
    ghost.waitOk = reacting or state.isReal or (not state.yielding and blocker and blocker.waitOk)
    ghost.stillT = ghost.speed < 0.3 and not ghost.waitOk and ((ghost.stillT or 0) + dt) or 0
    ghost.yieldTo = ghost.stillT > 0 and state.yielding and blocker or nil
    if ghost.forceGo then
        ghost.forceGo = ghost.forceGo - dt
        if ghost.forceGo <= 0 then ghost.forceGo = nil end
    end
    if ghost.speed < 0.3 or (dt > 0 and v - ghost.speed >= dt * 1.0) then
        ghost.brakeHold = BRAKE_HOLD
    elseif ghost.brakeHold then
        ghost.brakeHold = ghost.brakeHold > dt and ghost.brakeHold - dt or nil
    end
    if ghost.returnWait then ghost.returnWait = math.max(0, ghost.returnWait - dt) end
    local tgt = targetLat(ghost, change and not change.cancelled and change.lane or ghost.lane)
    local curLat = ghost.lat ~= nil and ghost.lat or tgt
    local vmax = math.min(1.8, 0.12 * ghost.speed)
    local want = holdLat and 0 or math.max(-vmax, math.min(vmax, (tgt - curLat) / 0.8))
    local latDv = want - (ghost.latV or 0)
    local latAcc = 1.5 * dt
    ghost.latV = (ghost.latV or 0) + (latDv > latAcc and latAcc or latDv < -latAcc and -latAcc or latDv)
    ghost.lat = curLat + ghost.latV * dt
    if change and not holdLat and math.abs(tgt - ghost.lat) <= LANE_CHANGE_SETTLED and math.abs(ghost.latV) <= 0.25 then
        if not change.cancelled then ghost.lane = change.lane end
        if change.returning ~= (change.cancelled == true) then
            ghost.homeLane, ghost.passedGhost = nil, nil
        else
            ghost.returnWait = RETURN_WAIT
        end
        ghost.laneChange = nil
    end
end

local function releaseYieldCycle(ghost)
    local other = ghost
    for _ = 1, 3 do
        other = other.yieldTo
        if not other or other == ghost or other.paused or other.forceGo or other.stillT < YIELD_TIMEOUT then return end
    end
    if other.yieldTo == ghost then ghost.forceGo, ghost.stillT = FORCE_GO_TIME, 0 end
end

local function resolveStoppedGhosts()
    for id, ghost in pairs(ghosts) do
        if not ghost.paused then
            if ghost.yieldTo and ghost.stillT >= YIELD_TIMEOUT then releaseYieldCycle(ghost) end
            if ghost.stillT > STUCK_TIME then
                local _, distance2 = nearest(ghostPose(ghost))
                if distance2 > KEEP * KEEP then ghosts[id] = nil end
            end
        end
    end
end

local function advance(dt)
    cycleGrid, cyclePositions, cycleOccupancy, cycleBuckets, cycleReservations = nil, nil, nil, nil, nil
    local grid, positions = indexPositions()
    local occupancy, reservations = laneOccupancy()
    for _, lanes in pairs(occupancy) do
        for _, queue in pairs(lanes) do
            -- Queue order keeps the leader on its original edge until its follower moves.
            for _, ghost in ipairs(queue) do
                move(ghost, dt, grid, positions[ghost], occupancy, nil, reservations, positions)
            end
        end
    end
    resolveStoppedGhosts()
end

local function advanceStep(dt, slice, slices)
    if slice == 1 or not cycleGrid or not cycleBuckets or #cycleBuckets ~= slices then
        cycleGrid, cyclePositions = indexPositions()
        cycleOccupancy, cycleReservations = laneOccupancy()
        cycleBuckets = {}
        for i = 1, slices do cycleBuckets[i] = {} end
        for edge, lanes in pairs(cycleOccupancy) do
            for lane, queue in pairs(lanes) do
                local bucket = cycleBuckets[(edge.id + lane) % slices + 1]
                bucket[#bucket + 1] = queue
            end
        end
    end
    for _, queue in ipairs(cycleBuckets[slice]) do
        local leader
        for i = #queue, 1, -1 do
            local ghost = queue[i]
            local position = cyclePositions[ghost]
            if ghosts[position.id] == ghost and not ghost.paused then
                ghost.leader = leader
                move(ghost, dt, cycleGrid, position, cycleOccupancy, cyclePositions, cycleReservations, cyclePositions)
                leader = ghost
            end
        end
    end
    if slice == slices then
        resolveStoppedGhosts()
        cycleGrid, cyclePositions, cycleOccupancy, cycleBuckets, cycleReservations = nil, nil, nil, nil, nil
    end
end

local function fill(limit, perPlayer, autoDistribute, densityScale)
    perPlayer = perPlayer or limit
    local scale = type(densityScale) == "number" and densityScale == densityScale
        and math.max(0.5, math.min(1, densityScale)) or 1
    if scale < 1 then perPlayer = math.floor(perPlayer * scale) end
    local quotas, focusCount = {}, #foci
    local automatic = autoDistribute == true and focusCount > 0
    local counts, candidates, spawned = {}, {}, {}
    local unpaused, total, paused, fixedCounts = {}, 0, 0, {}
    for id, ghost in pairs(ghosts) do
        local x, y
        if ghost.edge then
            x, y = ghostPose(ghost)
        elseif ghost.reservedPose then
            x, y = ghost.reservedPose[2] / 10, ghost.reservedPose[3] / 10
        end
        local index, d2
        if x then index, d2 = nearest(x, y) end
        if not ghost.paused and d2 > DESPAWN ^ 2 then
            ghosts[id] = nil
        else
            if index then counts[index] = (counts[index] or 0) + 1 end
            total = total + 1
            if ghost.paused then
                paused = paused + 1
                if index then fixedCounts[index] = (fixedCounts[index] or 0) + 1 end
            else
                unpaused[#unpaused + 1] = { id = id, d2 = d2, focus = index, x = x, y = y }
            end
        end
    end
    local movingBudget = math.floor(math.max(0, limit - paused) * scale)
    if scale < 1 then limit = paused + movingBudget end
    if automatic then
        -- Keep the physical cars in their own focus and divide the moving budget.
        local budget = scale < 1 and movingBudget or limit
        local share, remainder = math.floor(budget / focusCount), budget % focusCount
        for i = 1, focusCount do
            quotas[i] = share + (i <= remainder and 1 or 0) + (scale < 1 and (fixedCounts[i] or 0) or 0)
        end
    else
        for i = 1, focusCount do quotas[i] = perPlayer end
    end
    local overQuota = false
    for i, quota in ipairs(quotas) do
        if (counts[i] or 0) > quota then overQuota = true; break end
    end
    if total > limit or overQuota then
        table.sort(unpaused, function(a, b)
            if a.d2 == b.d2 then return a.id > b.id end
            return a.d2 > b.d2
        end)
        local trimBudget = automatic and scale == 1 and math.huge or MANUAL_TRIM_PER_FILL
        for _, entry in ipairs(unpaused) do
            local focus = entry.focus
            if total > limit or (focus and counts[focus] > quotas[focus]) then
                ghosts[entry.id] = nil
                total = total - 1
                if focus then counts[focus] = counts[focus] - 1 end
                trimBudget = trimBudget - 1
                if trimBudget == 0 then break end
            end
        end
    end
    if total >= limit then return spawned end
    local hasFreeQuota = false
    for i, quota in ipairs(quotas) do
        if (counts[i] or 0) < quota then
            hasFreeQuota = true
            break
        end
    end
    if not hasFreeQuota then return spawned end

    -- The largest possible gap makes a 3x3 cell search sufficient for every pair.
    local spawnCell, spawnGrid = MIN_GAP_GHOST + extraGap(maxLength, maxLength), {}
    local function addSpawnPoint(x, y, length)
        local ix, iy = math.floor(x / spawnCell), math.floor(y / spawnCell)
        local column = spawnGrid[ix] or {}
        spawnGrid[ix] = column
        local cell = column[iy] or {}
        column[iy] = cell
        cell[#cell + 1] = { x = x, y = y, length = length }
    end
    local function hasSpawnSpace(x, y, length)
        local ix, iy = math.floor(x / spawnCell), math.floor(y / spawnCell)
        for cx = ix - 1, ix + 1 do
            local column = spawnGrid[cx]
            if column then
                for cy = iy - 1, iy + 1 do
                    local cell = column[cy]
                    if cell then
                        for _, point in ipairs(cell) do
                            local spawnSpacing = MIN_GAP_GHOST + extraGap(length, point.length)
                            if (x - point.x) ^ 2 + (y - point.y) ^ 2 < spawnSpacing ^ 2 then return false end
                        end
                    end
                end
            end
        end
        return true
    end
    for _, entry in ipairs(unpaused) do
        local ghost = ghosts[entry.id]
        if ghost then addSpawnPoint(entry.x, entry.y, vehicleLength(ghost)) end
    end

    local keepDist = math.max(KEEP, MIN_DIST)
    local spawnMinDist = math.max(SPAWN_MIN, MIN_DIST)
    for i, focus in ipairs(foci) do candidates[i] = roads.nearby(focus[2], focus[3], SPAWN) end
    -- Give each occupied area an opportunity. Overlapping bubbles share the same ID space.
    for attempt = 1, math.min(64, (limit - total) * 8) do
        if total >= limit then break end
        local index, count
        for i, choices in ipairs(candidates) do
            local populated = counts[i] or 0
            if #choices > 0 and populated < quotas[i]
                and (not count or populated < count or (populated == count and (i + attempt) % focusCount == 0)) then
                index, count = i, populated
            end
        end
        if not index then break end
        -- If the emptiest focus has little suitable road, still try its neighbours.
        if attempt % 3 == 0 then index = (attempt / 3 - 1) % focusCount + 1 end
        local list = candidates[index]
        if #list > 0 and (counts[index] or 0) < quotas[index] then
            local edge = list[math.random(#list)]
            local s, lane = math.random() * edge.length, math.random(#edge.lanes)
            local id = nextId + 1
            local candidate = {
                edge = edge, s = s, lane = lane, speed = edge.speed, plan = {},
                cfgIdx = chooseConfig(id),
            }
            applyDriverProfile(id, candidate)
            candidate.lat = targetLat(candidate)
            ensureNextEdge(candidate)
            local x, y = ghostPose(candidate)
            local closestFocus, d2 = nearest(x, y)
            local clear = (counts[closestFocus] or 0) < quotas[closestFocus]
                and d2 >= spawnMinDist ^ 2 and d2 > keepDist ^ 2 and d2 < SPAWN ^ 2
            if clear then
                for _, obstacle in ipairs(obstacles) do
                    if (x - obstacle.x) ^ 2 + (y - obstacle.y) ^ 2 < 15 ^ 2 then clear = false; break end
                end
            end
            local length = vehicleLength(candidate)
            if clear and hasSpawnSpace(x, y, length) then
                nextId = id
                ghosts[id] = candidate
                addSpawnPoint(x, y, length)
                spawned[#spawned + 1] = nextId
                total = total + 1
                counts[closestFocus] = (counts[closestFocus] or 0) + 1
            end
        end
    end
    return spawned
end

local function lightFlags(ghost)
    if ghost.paused then return 0 end
    local flags = ghost.brakeHold and ghost.brakeHold > 0 and 1 or 0
    local change = ghost.laneChange
    local edge = ghost.edge
    local nextEdge = ghost.plan and ghost.plan[1]
    if change and not change.cancelled then
        return flags + (change.lane > ghost.lane and 2 or 4)
    elseif nextEdge and edge.length - ghost.s <= math.max(15, math.min(45, ghost.speed * 2.5))
        and turnAngle(edge, nextEdge) >= 0.30 then
        local cross = edge.dx * nextEdge.dy - edge.dy * nextEdge.dx
        return flags + (cross > 0 and 2 or 4)
    end
    return flags
end

local function snapshot(includeFlags)
    local rows = {}
    for id, ghost in pairs(ghosts) do
        if ghost.edge then
            local x, y, hx, hy = ghostPose(ghost)
            local yaw = math.floor(math.deg(math.atan2(hx, hy)) + 0.5) % 360
            local row = { id, math.floor(x * 10 + 0.5), math.floor(y * 10 + 0.5),
                yaw, math.floor(ghost.speed * 10 + 0.5), ghost.cfgIdx }
            local flags = includeFlags == true and lightFlags(ghost) or 0
            if flags ~= 0 then row[7] = flags end
            rows[#rows + 1] = row
        elseif ghost.reservedPose then
            rows[#rows + 1] = ghost.reservedPose
        end
    end
    return rows
end

M.pose = function(id)
    local ghost = ghosts[id]
    if ghost and ghost.edge then return ghostPose(ghost) end
end
M.advance = advance
M.advanceStep = advanceStep
M.fill = fill
M.snapshot = snapshot
M.restore = restore
M.pause = function(id, pose)
    local ghost = ghosts[id]
    if not ghost then
        ghost = {}
        ghosts[id] = ghost
    end
    ghost.paused = true
    if not ghost.edge and pose then
        ghost.reservedPose = pose[7] == nil and pose or { pose[1], pose[2], pose[3], pose[4], pose[5], pose[6] }
    end
    nextId = math.max(nextId, id)
end
M.resume = function(id, x, y, yaw, speed, cfgIdx)
    local previous = ghosts[id]
    ghosts[id] = project(id, x, y, yaw, speed, cfgIdx or (previous and previous.cfgIdx), 60)
    nextId = math.max(nextId, id)
end
M.setFoci = setFoci
M.setCatalog = setCatalog
M.setSettings = function(settings)
    local s = settings or {}
    SPAWN = s.ghostSpawnRadius or 340
    KEEP = s.ghostSpawnRadius and math.floor(SPAWN * 0.35 + 0.5) or 120
    SPAWN_MIN = s.ghostSpawnRadius and math.floor(SPAWN * 0.41 + 0.5) or 140
    DESPAWN = SPAWN + 80
    MIN_DIST, AGGRESSION = math.min(s.ghostMinDist or 0, SPAWN - 20), s.ghostAggression or 0.30
    local share = s.ghostOvertake
    overtakeShare = type(share) == "number" and share == share and math.max(0, math.min(1, share)) or 0.30
    playerReaction = s.ghostPlayerReaction == true
    greenWave = s.ghostGreenWave ~= false
    laneOffset = s.ghostLaneOffset ~= false
    mainRoadPriority = s.ghostMainRoadPriority ~= false
end
M.setObstacles = function(list) obstacles = list or {} end
M.setSignals = function(mapSignals)
    if type(mapSignals) == "table" then
        signals = mapSignals
    elseif signals then
        signals = nil
        for _, ghost in pairs(ghosts) do ghost.signDone, ghost.signWaiting, ghost.sigGo = nil, nil, nil end
    end
end
M.reset = function()
    ghosts, foci, obstacles, signals, nextId = {}, {}, {}, nil, 0
    cycleGrid, cyclePositions, cycleOccupancy, cycleBuckets, cycleReservations = nil, nil, nil, nil, nil
    setCatalog()
end
return M
