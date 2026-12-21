local function markerFromBytes(value)
    return value and #value == 65 and value:sub(65) == "\n" and
        value:sub(1, 64):match("^[0-9a-f]+$") and value:sub(1, 64) or nil
end

local function vector(transform)
    local id = string.rep("a", 64)
    local canonical = id .. "\n"
    if transform == "canonical" then return canonical end
    if transform == "no-final-lf" then return id end
    if transform == "crlf" then return id .. "\r\n" end
    if transform == "leading-space" then return " " .. canonical end
    if transform == "trailing-tab" then return id .. "\t\n" end
    if transform == "nbsp" then return id .. "\194\160\n" end
    if transform == "utf8-bom" then return "\239\187\191" .. canonical end
    if transform == "utf16le" or transform == "utf16be" then
        local encoded = {}
        for i = 1, #canonical do
            local b = canonical:byte(i)
            if transform == "utf16le" then encoded[#encoded + 1] = string.char(b, 0)
            else encoded[#encoded + 1] = string.char(0, b) end
        end
        return (transform == "utf16le" and "\255\254" or "\254\255") .. table.concat(encoded)
    end
    if transform == "utf32le" or transform == "utf32be" then
        local encoded = {}
        for i = 1, #canonical do
            local b = canonical:byte(i)
            if transform == "utf32le" then encoded[#encoded + 1] = string.char(b, 0, 0, 0)
            else encoded[#encoded + 1] = string.char(0, 0, 0, b) end
        end
        return (transform == "utf32le" and "\255\254\0\0" or "\0\0\254\255") .. table.concat(encoded)
    end
    if transform == "nul" then return string.rep("a", 32) .. "\0" .. string.rep("a", 32) .. "\n" end
    if transform == "uppercase" then return string.rep("A", 64) .. "\n" end
    if transform == "short" then return string.rep("a", 63) .. "\n" end
    if transform == "long" then return string.rep("a", 65) .. "\n" end
    error("unknown marker vector: " .. transform)
end

local file = assert(io.open("tests/overlay_marker_vectors.tsv", "rb"))
for line in file:lines() do
    line = line:gsub("\r$", "")
    local name, transform, expected = line:match("^([^|]+)|([^|]+)|([^|]+)$")
    assert(name and transform and expected, "malformed marker vector row")
    local accepted = markerFromBytes(vector(transform)) ~= nil
    assert(accepted == (expected == "true"), "marker vector failed: " .. name)
end
file:close()
print("Overlay marker byte contract passed.")
