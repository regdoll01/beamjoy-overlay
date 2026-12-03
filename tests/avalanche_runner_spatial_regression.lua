-- Verifies client routing and geometry contracts with mocked BeamNG APIs.
local scriptPath = debug.getinfo(1, "S").source:sub(2)
local testsDir = scriptPath:match("^(.*)[/\\\\][^/\\\\]+$") or "."
local clientDir = testsDir .. "/../BeamJoyClient/lua/ge/extensions/beamjoy/"
local builderOrigin, prefabOffset, activePrefab
local movesBuilder, movesTriggers = true, true
local removed = {}
local function expect(label, result)
    assert(result, "FAIL " .. label)
    print("PASS " .. label)
end

getCurrentLevelIdentifier = function() return "west_coast_usa" end
jsonReadFile = function()
    return {
        length = 100,
        beamjoyLayout = {
            spawns = { { x = 200, y = 3, z = 250 } },
            finish = { x = 200, y = 100, z = 250, width = 20, height = 6 },
        },
        subTrackPositions = { { x = 50, y = 0, z = 250, hdg = 0 } },
        subPieces = { { { piece = "init" }, { piece = "freeForward", length = 100 } } },
    }
end
local function makeSegment()
    return { index = 2, points = {
        { position = { x = builderOrigin, y = 0, z = 250 }, width = 20 },
        { position = { x = builderOrigin, y = 100, z = 250 }, width = 20 },
    } }
end
extensions = { util_trackBuilder_splineTrack = {
    load = function(track)
        builderOrigin = movesBuilder and track.subTrackPositions[1].x * 4 or 200
        return true
    end,
    removeTrack = function() builderOrigin = nil; return true end,
    getSegmentInfo = makeSegment,
    getEndOfTrack = makeSegment,
} }
spawnPrefab = function(name, _, position)
    assert(not activePrefab)
    prefabOffset = tonumber(position:match("^(-?%d+)"))
    activePrefab = name
    return true
end
removePrefab = function(name)
    assert(activePrefab == name)
    activePrefab = nil
    removed[#removed + 1] = name
    return true
end
scenetree = { findObject = function(name)
    assert(activePrefab)
    local second = name == "avalancheResetTrigger1"
    return { getPosition = function()
        return {
            x = 199.783981 + (movesTriggers and prefabOffset or 0),
            y = second and 194.65657 or -194.433517,
            z = second and 245.712494 or 255.235764,
        }
    end }
end }
MPConfig = { getNickname = function() return "local player" end }

local runner = dofile(clientDir .. "avalancheRunner.lua")
package.loaded["ge/extensions/beamjoy/avalancheRunner"] = runner
local callbacks = {}
beamjoy_communications = { addHandler = function(name, fn) callbacks[name] = fn end }
beamjoy_communications_ui = { send = function() end, addHandler = function() end }
local mode = dofile(clientDir .. "avalanche.lua")
mode.onInit()
local function lobby(id, sequence, offset)
    return { active = true, sessionId = id, sequence = sequence, map = "west_coast_usa",
        phase = "LOBBY", trackId = "Bumps", offsetX = offset, round = 0, participants = {} }
end

callbacks.avalancheState(lobby("a", 1, 0))
expect("first client track uses authored geometry", builderOrigin == 200 and prefabOffset == 0)
callbacks.avalancheState({ active = false, sequence = 2 })
callbacks.avalancheState(lobby("b", 3, 2600))
expect("joining the second session translates track, prefab and finish",
    builderOrigin == 2800 and prefabOffset == 2600 and mode.state.runtimeRoute.finish.x == 2800)
expect("first client prefab was released by its own name", removed[1] == "beamjoy-avalanche-a")
callbacks.avalancheState(lobby("a", 1, 0))
callbacks.avalancheState({ active = false, sequence = 2 })
expect("stale private snapshots cannot replace or clean up the second route",
    mode.state.sessionId == "b" and activePrefab == "beamjoy-avalanche-b")

movesTriggers = false
callbacks.avalancheState(lobby("c", 4, 2600))
expect("untranslated triggers fail closed before admitting the client",
    mode.state.runtimeErrorCode == "prefab_spawn_failed" and not activePrefab and not builderOrigin)
movesTriggers, movesBuilder = true, false
callbacks.avalancheState(lobby("c", 5, 2600))
expect("untranslated builder fails closed before spawning a prefab",
    mode.state.runtimeErrorCode == "unsupported_track_geometry" and not activePrefab and not builderOrigin)

mode.onServerLeave()
movesBuilder = true
callbacks.avalancheState(lobby("d", 1, 0))
expect("new server connection accepts a fresh snapshot sequence", activePrefab == "beamjoy-avalanche-d")
mode.onServerLeave()
print("All Avalanche client spatial regression checks passed.")
