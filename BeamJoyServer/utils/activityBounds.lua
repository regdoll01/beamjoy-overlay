local M = {}

local function finite(v)
    return type(v) == "number" and v == v and math.abs(v) < math.huge
end

function M.fromOrientedBox(box)
    if type(box) ~= "table" or type(box.center) ~= "table" or not finite(box.center.x)
        or not finite(box.center.y) or not finite(box.center.z) or not finite(box.yaw)
        or not finite(box.width) or box.width <= 0 or not finite(box.length) or box.length <= 0
        or not finite(box.height) or box.height <= 0 then return nil end
    local angle = math.rad(box.yaw)
    local c, s = math.abs(math.cos(angle)), math.abs(math.sin(angle))
    local halfWidth = (box.width * c + box.length * s) / 2
    local halfLength = (box.width * s + box.length * c) / 2
    local center = box.center
    return {
        minX = center.x - halfWidth, maxX = center.x + halfWidth,
        minY = center.y - halfLength, maxY = center.y + halfLength,
        minZ = center.z, maxZ = center.z + box.height,
    }
end

-- Unknown or touching volumes cannot be certified as separate.
function M.overlaps(a, b)
    if not a or not b then return true end
    return a.minX <= b.maxX and a.maxX >= b.minX
        and a.minY <= b.maxY and a.maxY >= b.minY
        and a.minZ <= b.maxZ and a.maxZ >= b.minZ
end

return M
