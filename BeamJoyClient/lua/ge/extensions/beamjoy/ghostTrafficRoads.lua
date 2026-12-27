-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local CELL = 100
local graph, grid, edges, heights

local function cell(x, y)
    return x .. ":" .. y
end

local function reset()
    graph, grid, edges, heights = nil, {}, {}, {}
end
reset()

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
        if length < 0.5 then return end
        local lanes = {}
        local layout = link.lanes
        if type(layout) ~= "string" or layout == "" then layout = link.oneWay and "+" or "-+" end
        local width = math.min(graph[from].radius or 3.5, graph[to].radius or 3.5)
        for i = 1, #layout do
            if layout:sub(i, i) == (forward and "+" or "-") then
                local offset = width * ((2 * i - 1) / #layout - 1)
                lanes[#lanes + 1] = forward and offset or -offset
            end
        end
        if #lanes == 0 then return end
        outgoing[from] = outgoing[from] or {}
        outgoing[to] = outgoing[to] or {}
        local edge = { id = #edges + 1, from = from, to = to, a = a, b = b, length = length,
            dx = dx / length, dy = dy / length, lanes = lanes, next = outgoing[to],
            speed = math.max(5, math.min(link.speedLimit or 14, 36)) }
        edges[edge.id] = edge
        table.insert(outgoing[from], edge)
        for x = math.floor((math.min(a.x, b.x) - width) / CELL), math.floor((math.max(a.x, b.x) + width) / CELL) do
            for y = math.floor((math.min(a.y, b.y) - width) / CELL), math.floor((math.max(a.y, b.y) + width) / CELL) do
                local key = cell(x, y)
                grid[key] = grid[key] or {}
                table.insert(grid[key], edge)
            end
        end
    end
    for id, node in pairs(graph) do
        seen[id] = seen[id] or {}
        for linked, link in pairs(node.links or {}) do
            if linked ~= id and graph[linked] and not (seen[linked] and seen[linked][id]) and
                (link.drivability or 1) >= 0.75 and link.type ~= "private" and not link.gatedRoad then
                seen[id][linked] = true
                local from, to = id, linked
                if link.inNode == linked then from, to = linked, id end
                add(from, to, link, true)
                if not link.oneWay then add(to, from, link, false) end
            end
        end
    end
    return #edges > 0
end

local function nearby(x, y, radius)
    local result, seen = {}, {}
    for ix = math.floor((x - radius) / CELL), math.floor((x + radius) / CELL) do
        for iy = math.floor((y - radius) / CELL), math.floor((y + radius) / CELL) do
            for _, edge in ipairs(grid[cell(ix, iy)] or {}) do
                if not seen[edge] then
                    seen[edge] = true
                    result[#result + 1] = edge
                end
            end
        end
    end
    return result
end

local function point(edge, distance, lane)
    local lateral = edge.lanes[lane]
    return edge.a.x + edge.dx * distance + edge.dy * lateral,
        edge.a.y + edge.dy * distance - edge.dx * lateral,
        edge.a.z + (edge.b.z - edge.a.z) * distance / edge.length
end

local function closest(x, y, hx, hy, maxDist)
    local best, bestS, bestLane, bestScore
    for _, edge in ipairs(nearby(x, y, maxDist)) do
        local s = math.max(0, math.min(edge.length, (x - edge.a.x) * edge.dx + (y - edge.a.y) * edge.dy))
        for lane in ipairs(edge.lanes) do
            local px, py = point(edge, s, lane)
            local d2 = (x - px) ^ 2 + (y - py) ^ 2
            local score = d2 + 16 * (1 - edge.dx * hx - edge.dy * hy)
            if d2 <= maxDist ^ 2 and (not bestScore or score < bestScore) then
                best, bestS, bestLane, bestScore = edge, s, lane, score
            end
        end
    end
    return best, bestS, bestLane
end

-- Render-only, after the caller checks local viewing distance; use the graph elevation as
-- a guide so a bridge overhead doesn't pull traffic off its road.
local function profile(edge, distance, lane)
    local sample = math.floor(distance / 5 + 0.5)
    local key = cell(edge.id, lane) .. ":" .. sample
    if not heights[key] then
        local x, y, z = point(edge, math.min(sample * 5, edge.length), lane)
        local depth = castRayStatic(vec3(x, y, z + 3), vec3(0, 0, -1), 7)
        heights[key] = depth and depth < 7 and 3 - depth or 0
    end
    local _, _, z = point(edge, distance, lane)
    return z + heights[key]
end

M.build = build
M.reset = reset
M.nearby = nearby
M.point = point
M.closest = closest
M.profile = profile
return M
