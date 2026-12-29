-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local CELL = 100
local PSTEP, PSIDE = 4, 0.9
local MIN_REV_OFFSET = 1.3
local RAYS_PER_FRAME = 160
local MAX_HEIGHT_CACHE = 4000
local graph, grid, edges, heights
local heightOrder, heightHead, heightCount
local visitStamp
local rayBudget = RAYS_PER_FRAME
local probe, downDir

local function beginFrame()
    rayBudget = RAYS_PER_FRAME
end

local function reset()
    graph, grid, edges, heights = nil, {}, {}, {}
    heightOrder, heightHead, heightCount = {}, 1, 0
    visitStamp = 0
    rayBudget = RAYS_PER_FRAME
end
reset()

local function clampRevOffset(edge, lat)
    if edge.rev and lat < MIN_REV_OFFSET and lat > -MIN_REV_OFFSET then
        return lat >= 0 and MIN_REV_OFFSET or -MIN_REV_OFFSET
    end
    return lat
end

local function build()
    local current = map.getMap()
    if not current or not current.nodes or not next(current.nodes) then return false end
    if current.nodes == graph then return #edges > 0 end
    reset()
    graph = current.nodes
    local outgoing, seen = {}, {}
    local function add(from, to, link, forward)
        local a, b = graph[from].pos, graph[to].pos
        local dx, dy = b.x - a.x, b.y - a.y
        local length = math.sqrt(dx * dx + dy * dy)
        if length < 0.5 then return nil end
        local laneFracs = {}
        local layout = link.lanes
        if type(layout) ~= "string" or layout == "" then layout = link.oneWay and "+" or "-+" end
        local rA = graph[from].radius or 3.5
        local rB = graph[to].radius or 3.5
        local width = math.min(rA, rB)
        for i = 1, #layout do
            if layout:sub(i, i) == (forward and "+" or "-") then
                local offset = (2 * i - 1) / #layout - 1
                laneFracs[#laneFracs + 1] = forward and offset or -offset
            end
        end
        if #laneFracs == 0 then return nil end
        table.sort(laneFracs, function(x, y) return x > y end)
        local lanes = {}
        for i, frac in ipairs(laneFracs) do
            lanes[i] = width * frac
        end
        outgoing[from] = outgoing[from] or {}
        outgoing[to] = outgoing[to] or {}
        local edge = {
            id = #edges + 1, from = from, to = to, a = a, b = b, length = length,
            rA = rA, rB = rB, dx = dx / length, dy = dy / length, dz = (b.z - a.z) / length,
            lanes = lanes, laneFracs = laneFracs, next = outgoing[to],
            speed = math.max(5, math.min(link.speedLimit or 14, 36)),
        }
        edges[edge.id] = edge
        table.insert(outgoing[from], edge)
        local pad = math.max(rA, rB, MIN_REV_OFFSET)
        for ix = math.floor((math.min(a.x, b.x) - pad) / CELL), math.floor((math.max(a.x, b.x) + pad) / CELL) do
            local column = grid[ix]
            if not column then
                column = {}
                grid[ix] = column
            end
            for iy = math.floor((math.min(a.y, b.y) - pad) / CELL), math.floor((math.max(a.y, b.y) + pad) / CELL) do
                local bucket = column[iy]
                if not bucket then
                    bucket = {}
                    column[iy] = bucket
                end
                bucket[#bucket + 1] = edge
            end
        end
        return edge
    end
    for id, node in pairs(graph) do
        seen[id] = seen[id] or {}
        for linked, link in pairs(node.links or {}) do
            if linked ~= id and graph[linked] and not (seen[linked] and seen[linked][id]) and
                (link.drivability or 1) >= 0.75 and link.type ~= "private" and not link.gatedRoad then
                seen[id][linked] = true
                local from, to = id, linked
                if link.inNode == linked then from, to = linked, id end
                local f = add(from, to, link, true)
                if not link.oneWay then
                    local r = add(to, from, link, false)
                    if f and r then
                        f.rev, r.rev = r, f
                        for i, lat in ipairs(f.lanes) do f.lanes[i] = clampRevOffset(f, lat) end
                        for i, lat in ipairs(r.lanes) do r.lanes[i] = clampRevOffset(r, lat) end
                    end
                end
            end
        end
    end
    return #edges > 0
end

local function nearby(x, y, radius)
    local result = {}
    visitStamp = visitStamp + 1
    for ix = math.floor((x - radius) / CELL), math.floor((x + radius) / CELL) do
        local column = grid[ix]
        if column then
            for iy = math.floor((y - radius) / CELL), math.floor((y + radius) / CELL) do
                local bucket = column[iy]
                if bucket then
                    for _, edge in ipairs(bucket) do
                        if edge.visitStamp ~= visitStamp then
                            edge.visitStamp = visitStamp
                            result[#result + 1] = edge
                        end
                    end
                end
            end
        end
    end
    return result
end

local function laneLat(edge, distance, lane)
    local t = edge.length > 0 and (distance / edge.length) or 0
    if t < 0 then t = 0 elseif t > 1 then t = 1 end
    local fracs = edge.laneFracs
    if fracs and #fracs > 0 then
        local idx = math.max(1, math.min(lane, #fracs))
        local rA = edge.rA or 3.5
        local rB = edge.rB or rA
        return clampRevOffset(edge, (rA + (rB - rA) * t) * fracs[idx])
    end
    local lanes = edge.lanes
    local idx = math.max(1, math.min(lane, #lanes))
    return clampRevOffset(edge, lanes[idx])
end

local function pointLat(edge, distance, lateral)
    local t = edge.length > 0 and (distance / edge.length) or 0
    if t < 0 then t = 0 elseif t > 1 then t = 1 end
    return edge.a.x + edge.dx * distance + edge.dy * lateral,
        edge.a.y + edge.dy * distance - edge.dx * lateral,
        edge.a.z + (edge.b.z - edge.a.z) * t
end

local function point(edge, distance, lane)
    return pointLat(edge, distance, laneLat(edge, distance, lane))
end

local function closest(x, y, hx, hy, maxDist)
    local best, bestS, bestLane, bestScore
    local maxDist2 = maxDist ^ 2
    visitStamp = visitStamp + 1
    for ix = math.floor((x - maxDist) / CELL), math.floor((x + maxDist) / CELL) do
        local column = grid[ix]
        if column then
            for iy = math.floor((y - maxDist) / CELL), math.floor((y + maxDist) / CELL) do
                local bucket = column[iy]
                if bucket then
                    for _, edge in ipairs(bucket) do
                        if edge.visitStamp ~= visitStamp then
                            edge.visitStamp = visitStamp
                            local s = math.max(0, math.min(edge.length,
                                (x - edge.a.x) * edge.dx + (y - edge.a.y) * edge.dy))
                            local headingPenalty = 16 * (1 - edge.dx * hx - edge.dy * hy)
                            for lane in ipairs(edge.lanes) do
                                local px, py = point(edge, s, lane)
                                local d2 = (x - px) ^ 2 + (y - py) ^ 2
                                local score = d2 + headingPenalty
                                if d2 <= maxDist2 and (not bestScore or score < bestScore) then
                                    best, bestS, bestLane, bestScore = edge, s, lane, score
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return best, bestS, bestLane
end

local function consumeRay()
    if rayBudget <= 0 then return false end
    rayBudget = rayBudget - 1
    return true
end

local function castGround(x, y, zStart, maxDist)
    if not consumeRay() then return nil, true end
    if be and be.getSurfaceHeightBelow then
        probe = probe or vec3(0, 0, 0)
        probe.x, probe.y, probe.z = x, y, zStart
        local h = be:getSurfaceHeightBelow(probe)
        if h and h >= zStart - maxDist then return h, false end
        return nil, false
    end
    if castRayStatic then
        downDir = downDir or vec3(0, 0, -1)
        local depth = castRayStatic(vec3(x, y, zStart), downDir, maxDist)
        if depth and depth < maxDist then return zStart - depth, false end
    end
    return nil, false
end

-- Render-only ground probe using graph elevation as a guide so an overhead bridge
-- doesn't pull traffic off its road. Shares the per-frame raycast budget.
-- Returns (height, budgetExhausted).
local function surface(x, y, zg)
    local h, out = castGround(x, y, zg + 3, 7)
    if out then return nil, true end
    if not h or h < zg - 6 then return nil, false end
    if h > zg + 0.35 then
        -- Start below low obstacles as well as overhead decks.
        local start = math.min(zg + 0.9, h - 0.01)
        local h2, out2 = castGround(x, y, start, start - zg + 4)
        if out2 then return h, true end
        if h2 and h - h2 > 0.35 and h2 > zg - 1 then return h2, false end
    end
    return h, false
end

-- Render-only, after the caller checks local viewing distance; returns (z, roll).
-- Never caches an incomplete sample when the per-frame raycast budget runs out.
local function profile(edge, distance, lane)
    local clamped = math.max(0, math.min(edge.length, distance))
    local sample = math.floor(clamped / PSTEP + 0.5)
    local key = edge.id .. ":" .. lane .. ":" .. sample
    local entry = heights[key]
    if not entry then
        if rayBudget < 3 then
            local _, _, gz = point(edge, distance, lane)
            return gz, 0
        end
        local s = math.min(sample * PSTEP, edge.length)
        local x, y, zg = point(edge, s, lane)
        local zm, outM = surface(x, y, zg)
        local zl, outL
        if not outM then zl, outL = surface(x - edge.dy * PSIDE, y + edge.dx * PSIDE, zg) end
        local zr, outR
        if not outM and not outL then zr, outR = surface(x + edge.dy * PSIDE, y - edge.dx * PSIDE, zg) end
        local zc = zm or zg
        local lVal = (zl and math.abs(zl - zc) <= 0.3) and zl or zc
        local rVal = (zr and math.abs(zr - zc) <= 0.3) and zr or zc
        local roll = (rVal - lVal) / (2 * PSIDE)
        if outM or outL or outR then
            local _, _, z = point(edge, distance, lane)
            return z + (zc - zg), roll
        end
        entry = { off = zc - zg, roll = roll }
        if heightCount == MAX_HEIGHT_CACHE then
            heights[heightOrder[heightHead]] = nil
            heightOrder[heightHead] = key
            heightHead = heightHead % MAX_HEIGHT_CACHE + 1
        else
            heightCount = heightCount + 1
            heightOrder[heightCount] = key
        end
        heights[key] = entry
    end
    local _, _, z = point(edge, distance, lane)
    return z + entry.off, entry.roll
end

M.PSTEP = PSTEP
M.RAYS_PER_FRAME = RAYS_PER_FRAME
M.beginFrame = beginFrame
M.getRayBudget = function() return rayBudget end
M.build = build
M.reset = reset
M.nearby = nearby
M.laneLat = laneLat
M.pointLat = pointLat
M.point = point
M.closest = closest
M.surface = surface
M.profile = profile
return M
