-- Real Avalanche DAO and service against an in-memory BeamJoy storage boundary.
local script = debug.getinfo(1, "S").source:sub(2)
local root = (script:match("^(.*)[/\\][^/\\]+$") or ".") .. "/../BeamJoyServer/"
local function module(path, env)
    local chunk = assert(loadfile(root .. path))
    if env then setfenv(chunk, env) end
    return chunk()
end
local files, dirs, listing, errors = {}, { db = true }, {}, {}
local function norm(p) return tostring(p):gsub("\\", "/") end
dao_main = {
    getDbPath = function() return "db" end,
    get = function(path) return files["db/" .. path] end,
    save = function(path, row)
        files["db/" .. path] = row
        listing[#listing + 1] = path:match("[^/]+$")
    end,
}
FS = {
    Exists = function(path) path = norm(path); return dirs[path] or files[path] ~= nil end,
    CreateDirectory = function(path) dirs[norm(path)] = true end,
    ListFiles = function() return listing end,
}
LogError = function(message) errors[#errors + 1] = message end
local checks = 0
local function check(label, ok) assert(ok, label); checks = checks + 1; print("PASS " .. label) end
local function event(session, round, id, name, track, ms)
    return { schemaVersion = 1, sessionId = session, round = round, beammpID = id,
        name = name, trackId = track or "Bumps", difficulty = "medium", elapsedMs = ms or 3000 }
end
local dao = module("dao/avalancheLeaderboard.lua")
check("valid finish records", dao.recordRound(event("avalanche-test-a", 1, "account-A", "Alpha")))
check("same session and round deduplicated", not dao.recordRound(event("avalanche-test-a", 1, "account-B", "Bravo")))
check("second round independent", dao.recordRound(event("avalanche-test-a", 2, "account-A", "Alpha", "Straight Up", 2500)))
check("second account records", dao.recordRound(event("avalanche-test-b", 1, "account-B", "Bravo", "Bumps", 2000)))
check("invalid identity rejected", not dao.recordRound(event("avalanche-test-c", 1, "guest", "Guest")))
check("invalid name rejected", not dao.recordRound(event("avalanche-test-c", 1, "account-C", "Bad\nName")))
check("invalid path rejected", not dao.recordRound(event("../escape", 1, "account-C", "Charlie")))
check("invalid elapsed rejected", not dao.recordRound(event("avalanche-test-c", 1, "account-C", "Charlie", "Bumps", math.huge)))
check("invalid schema rejected", not dao.recordRound({ schemaVersion = 2, sessionId = "avalanche-test-c", round = 1,
    beammpID = "account-C", name = "Charlie", trackId = "Bumps", difficulty = "medium", elapsedMs = 3000 }))
check("unknown track rejected", not dao.recordRound(event("avalanche-test-c", 1, "account-C", "Charlie", "Unknown", 3000)))
check("invalid difficulty rejected", not dao.recordRound({ schemaVersion = 1, sessionId = "avalanche-test-c", round = 1,
    beammpID = "account-C", name = "Charlie", trackId = "Bumps", difficulty = "extreme", elapsedMs = 3000 }))
local board = dao.board("account-A", 1, "finishes")
check("finishes sort and mine", board.rows[1].name == "Alpha" and board.rows[1].finishes == 2 and board.mine.rank == 1)
check("public board hides account IDs", board.rows[1].id == nil and board.rows[1].beammpID == nil)
check("track filter counts only selected track", dao.board(nil, 1, "finishes", "Bumps").rows[1].name == "Bravo")
check("best time sort", dao.board(nil, 1, "bestTime").rows[1].bestTimeMs == 2000)
check("guest has no mine", dao.board(nil, 1, "finishes").mine == nil)
check("page bounded", dao.board(nil, 1001, "finishes").page == 1000)
check("unknown filter rejected", dao.board(nil, 1, "finishes", "Unknown") == nil)
check("name cache updates without changing identity", dao.updateName("account-A", "Alice") and dao.board("account-A", 1).mine.name == "Alice")
local saved = "db/avalancheLeaderboard/rounds/avalanche-test-a-1.json"
files[saved].schemaVersion = 99
local restarted = module("dao/avalancheLeaderboard.lua")
check("corrupt event skipped on restart", restarted.board(nil, 1).mine == nil and restarted.board(nil, 1).rows[1].name == "Bravo")
check("corrupt existing path is not overwritten", not restarted.recordRound(event("avalanche-test-a", 1, "account-A", "Alpha")))
check("corrupt event logged", #errors >= 1)
local oldList = FS.ListFiles
FS.ListFiles = function() return nil end
local unavailable = module("dao/avalancheLeaderboard.lua")
check("listing failure is not empty success", unavailable.board(nil, 1) == nil)
FS.ListFiles = oldList
local oldGet = dao_main.get
dao_main.get = function(path)
    if path:find("avalanche%-test%-a%-2") then error("read failure") end
    return oldGet(path)
end
local partial = module("dao/avalancheLeaderboard.lua")
check("read failure skips damaged event", partial.board(nil, 1).players == 1)
dao_main.get = oldGet
local oldSave = dao_main.save
dao_main.save = function() error("disk full") end
check("save failure does not mutate board", not dao.recordRound(event("avalanche-test-save", 1, "account-Z", "Zulu"))
    and dao.board(nil, 1).players == 2)
dao_main.save = oldSave
local names = { [1] = "Account", [2] = "Visitor", [3] = "Impersonator",
    [4] = "Runner", [5] = "Legit", [6] = "Rounded" }
local players = { find = function(_, predicate)
    for id, name in pairs(names) do
        local player = { playerID = id, playerName = name, guest = id == 2 }
        if predicate(player) then return player end
    end
end }
local sent = {}
local env = setmetatable({ dao_avalancheLeaderboard = dao, services_players = { players = players, pending = {} },
    MP = { GetPlayerName = function(id) return names[id] end }, GetCurrentTime = function() return 100 end,
    communications_rx = { addHandler = function() end },
    communications_tx = { sendToPlayer = function(_, _, data) sent[#sent + 1] = data end } }, { __index = _G })
local service = module("services/avalancheLeaderboard.lua", env)
service.captureAuth("Account", "", false, { beammp = "account-C" })
service.onPlayerConnecting(1)
service.captureAuth("Visitor", "", true, { beammp = "account-D" })
service.onPlayerConnecting(2)
service.captureAuth("Impersonator", "", false, { beammp = "account-C" })
service.onPlayerConnecting(3)
check("authenticated finish uses captured account", service.recordFinishedRound("avalanche-test-c", 1, "Bumps", "medium", 10, 1, "Account", 5200, 15))
check("five-second finish cannot undercut server floor", service.recordFinishedRound(
    "avalanche-floor-5", 1, "Bumps", "medium", 100, 1, "Account", 1000, 105)
    and dao.board("account-C", 1).mine.bestTimeMs == 5000)
check("guest finish excluded", not service.recordFinishedRound("avalanche-test-d", 1, "Bumps", "medium", 10, 2, "Visitor", 5200, 15))
check("concurrent account collision excluded", not service.recordFinishedRound("avalanche-test-e", 1, "Bumps", "medium", 10, 3, "Impersonator", 5200, 15))
check("claimed winner name must match connection", not service.recordFinishedRound("avalanche-test-f", 1, "Bumps", "medium", 10, 1, "Wrong", 5200, 15))
service.captureAuth("Runner", "", false, { beammp = "account-R" })
service.onPlayerConnecting(4)
check("two-second finish with one-second claim rejected", not service.recordFinishedRound(
    "avalanche-early-2", 1, "Bumps", "medium", 100, 4, "Runner", 1000, 102)
    and dao.board("account-R", 1).mine == nil)
check("four-second finish rejected", not service.recordFinishedRound(
    "avalanche-early-4", 1, "Bumps", "medium", 100, 4, "Runner", 4000, 104)
    and dao.board("account-R", 1).mine == nil)
check("spoofed zero finish persists with server elapsed", service.recordFinishedRound(
    "avalanche-spoof-12", 1, "Bumps", "medium", 100, 4, "Runner", 0, 112)
    and dao.board("account-R", 1).mine.bestTimeMs == 12000)
check("same-second zero cannot become a best time", not service.recordFinishedRound(
    "avalanche-spoof-now", 1, "Bumps", "medium", 112, 4, "Runner", 0, 112)
    and dao.board("account-R", 1).mine.bestTimeMs == 12000)
service.captureAuth("Legit", "", false, { beammp = "account-L" })
service.onPlayerConnecting(5)
check("legitimate fractional finish preserved", service.recordFinishedRound(
    "avalanche-legit-12", 1, "Bumps", "medium", 100, 5, "Legit", 12345, 112)
    and dao.board("account-L", 1).mine.bestTimeMs == 12345)
service.captureAuth("Rounded", "", false, { beammp = "account-Q" })
service.onPlayerConnecting(6)
check("integer os.time truncation preserves 12400ms at 13s delta", service.recordFinishedRound(
    "avalanche-trunc-13", 1, "Bumps", "medium", 100, 6, "Rounded", 12400, 113)
    and dao.board("account-Q", 1).mine.bestTimeMs == 12400)
check("missing server clock rejected", not service.recordFinishedRound(
    "avalanche-no-clock", 1, "Bumps", "medium", 100, 5, "Legit", 1000))
service.leaderboardRequest({ sender = true, senderID = 2 }, 1, "finishes")
check("guest reads board without mine", #sent == 1 and sent[1].mine == nil)
service.leaderboardRequest({ sender = true, senderID = 2 }, 1, "finishes")
check("request rate limited", #sent == 1)
for i = 1, 52 do
    check("bulk event " .. i, dao.recordRound(event("avalanche-bulk-" .. i, 1,
        "bulk-" .. i, string.format("Bulk %02d", i), "Straight Up", 3000)))
end
local firstPage = dao.board(nil, 1, "bestTime")
local secondPage = dao.board(nil, 2, "bestTime")
check("page size is 50", #firstPage.rows == 50 and #secondPage.rows == 8 and firstPage.size == 50)
check("tied finish times order by name", firstPage.rows[3].name == "Bulk 01"
    and firstPage.rows[4].name == "Bulk 02")
print("PASS Avalanche leaderboard regression: " .. checks .. " checks")
