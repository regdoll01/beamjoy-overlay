-- Real Escort leaderboard DAO/service + the real Escort grid's leave/disconnect/debug/cancel paths.
local files, dirs, dirsCreated = {}, { ["db"] = true }, {}
local function norm(p) return tostring(p):gsub("\\", "/"):gsub("/+$", "") end
dao_main = {
    getDbPath = function() return "db" end,
    get = function(p) return files[norm("db/" .. p)] end,
    save = function(p, value)
        p = norm(p); files[norm("db/" .. p)] = value
        local parent, name = p:match("^(.*)/([^/]+)$")
        local key = "__listed:" .. norm("db/" .. parent)
        files[key] = files[key] or {}; table.insert(files[key], name)
    end,
}
FS = {
    Exists = function(p) p = norm(p); return dirs[p] or files[p] ~= nil end,
    CreateDirectory = function(p) dirs[norm(p)] = true end,
    ListFiles = function(p) return files["__listed:" .. norm(p)] or {} end,
}
function LogError(message) error(message) end

local collectionMethods = {}
local collection
function collectionMethods:forEach(fn) for k, v in pairs(self) do fn(v, k) end end
function collectionMethods:length() local n = 0; for _ in pairs(self) do n = n + 1 end; return n end
function collectionMethods:keys() local a = {}; for k in pairs(self) do a[#a + 1] = k end; return a end
function collectionMethods:values() local a = {}; for _, v in pairs(self) do a[#a + 1] = v end; return a end
function collectionMethods:find(fn) for k, v in pairs(self) do if fn(v, k) then return v end end end
function collectionMethods:filter(fn) local out = collection(); for k, v in pairs(self) do if fn(v, k) then out[k] = v end end; return out end
function collectionMethods:map(fn) local out = collection(); local i = 0; for k, v in pairs(self) do i = i + 1; out[i] = fn(v, k) end; return out end
local collectionMeta = { __index = collectionMethods }
collection = function() return setmetatable({}, collectionMeta) end
function Table() return collection() end
table.clone = table.clone or function(v) local o = {}; for k, x in pairs(v) do o[k] = x end; return o end
table.map = table.map or function(t, fn) local o = {}; for i, v in ipairs(t) do o[i] = fn(v, i) end; return o end

-- Resolve from this file, independently of the machine and current working directory.
local scriptPath = debug.getinfo(1, "S").source:sub(2)
local testsDir = scriptPath:match("^(.*)[/\\][^/\\]+$") or "."
local root = testsDir .. "/../BeamJoyServer/"
local function loadModule(path, env)
    local f, err = loadfile(root .. path); assert(f, err)
    if env then setfenv(f, env) end
    return f()
end
local dao = loadModule("dao/escortLeaderboard.lua")
local players = collection()
local pending, beamNames = {}, {}
local servicesPlayers = { players = players, pending = pending }
local env = {
    dao_escortLeaderboard = dao, services_players = servicesPlayers,
    MP = { GetPlayerName = function(id) return beamNames[id] end },
    GetCurrentTime = function() return 100 end,
    communications_rx = { addHandler = function() end },
    communications_tx = { sendToPlayer = function() end },
}
local service = loadModule("services/escortLeaderboard.lua", setmetatable(env, { __index = _G }))
local checks = 0
local function check(label, condition)
    assert(condition, "FAIL " .. label); checks = checks + 1; print("PASS " .. label)
end
local function connect(id, name, account, guest)
    beamNames[id] = name
    service.captureAuth(name, "", guest == true, account and { beammp = account } or {})
    pending[name] = { guest = guest == true, beammpID = account }
    service.onPlayerConnecting(id)
    players[id] = { playerID = id, playerName = name, guest = guest == true }
end
connect(1, "Alpha", "account-A", false)
connect(2, "Bravo", "account-B", false)
connect(3, "Guest", "account-G", true)
check("guest auth is rejected even with a supplied account-like identifier", service.captureMatchParticipant("escort-auth-test-001", { playerID = 3, team = "delivery" }) == false)

local sessionID = "escort-normal-result-001"
local delivery = { playerID = 1, playerName = "Alpha", team = "delivery", isCargo = true }
local interception = { playerID = 2, playerName = "Bravo", team = "interception" }
check("cargo subrole maps to delivery team", service.captureMatchParticipant(sessionID, delivery))
check("opposing role maps to interception team", service.captureMatchParticipant(sessionID, interception))
check("leave recorded against captured auth identity", service.recordParticipantLeft(sessionID, delivery))
check("same-account rejoin cannot erase an already recorded departure", service.captureMatchParticipant(sessionID, delivery))
local finished = { id = sessionID, state = "FINISHED", startedAt = 10, winner = "interception", winReason = "deliveryWipedOut", participants = Table() }
check("real final winner gives winner-side authenticated account a win", service.recordFinishedMatch(finished))
local boardA = dao.board("account-A", 1, "wins")
local boardB = dao.board("account-B", 1, "wins")
check("departed player receives loss despite later rejoin", boardA.mine and boardA.mine.wins == 0 and boardA.mine.games == 1)
check("server-winning interception role receives win", boardB.mine and boardB.mine.wins == 1 and boardB.mine.games == 1)
check("public leaderboard rows omit account IDs", boardB.rows[1].beammpID == nil and boardB.rows[1].id == nil)
check("duplicate completion cannot append another match", service.recordFinishedMatch(finished) == false)

-- The active Escort rules currently never emit a draw. The persistence contract nevertheless keeps
-- an explicitly supplied authoritative draw distinct from a loss; no gameplay draw is invented.
connect(4, "Charlie", "account-C", false)
local drawID = "escort-authoritative-draw-001"
service.captureMatchParticipant(drawID, { playerID = 4, team = "delivery" })
check("explicit final draw persists as draw, not loss", service.recordFinishedMatch({ id = drawID,
    state = "FINISHED", startedAt = 10, winner = "draw", winReason = "cargoSurvived", participants = Table() }))
local drawBoard = dao.board("account-C", 1, "games")
check("draw increments games without wins or losses", drawBoard.mine.games == 1 and drawBoard.mine.wins == 0 and drawBoard.mine.rate == 0)

local debugID = "escort-debug-result-001"
service.captureMatchParticipant(debugID, { playerID = 2, team = "interception" })
check("debug final result excluded", service.recordFinishedMatch({ id = debugID, state = "FINISHED", startedAt = 10,
    winner = "interception", winReason = "debug", participants = Table() }) == false)
local abortID = "escort-no-final-result-001"
service.captureMatchParticipant(abortID, { playerID = 2, team = "interception" })
check("session without server final result invents no match", service.recordFinishedMatch({ id = abortID,
    state = "FINISHED", startedAt = 10, winner = nil, winReason = nil, participants = Table() }) == false)
local cancelID = "escort-cancel-lobby-001"
service.captureMatchParticipant(cancelID, { playerID = 2, team = "interception" })
service.discardMatch(cancelID)
check("cancelled lobby discarded without result", dao.recordMatch(cancelID, {}) == false)

-- Reload the real DAO over the same in-memory disk to exercise persistence reconstruction.
dao = loadModule("dao/escortLeaderboard.lua")
check("match ledger survives DAO reload", dao.board("account-B", 1, "wins").mine.wins == 1)
check("opaque invalid guest marker never becomes an account key", dao.validID("guest") == nil)
connect(8, "AlphaRenamed", "account-A", false)
local renameID = "escort-rename-account-001"
service.captureMatchParticipant(renameID, { playerID = 8, team = "delivery" })
check("renamed authenticated account records one additional match", service.recordFinishedMatch({ id = renameID,
    state = "FINISHED", startedAt = 20, winner = "delivery", winReason = "cargoSurvived", participants = Table() }))
local renamedRow = loadModule("dao/escortLeaderboard.lua").board("account-A", 1, "games").mine
check("rename remains one account and refreshes display name", renamedRow.games == 2 and renamedRow.wins == 1 and renamedRow.name == "AlphaRenamed")

-- Drive the real Escort grid's disconnect/team-empty and debug/cancel routes with the real stats service.
local gridEnv = {
    Table = Table, GetCurrentTime = function() return 100 end,
    services_escort = {}, services_vehiclePresets = {}, services_identity = { getIdentityKey = function() return nil end },
    services_races = {}, services_escortLeaderboard = service, services_players = { players = players },
    services_permissions = { isStaff = function() return true end }, services_chat = { directSend = function() end, COLORS = { ERROR = "error" } },
    services_chatCommands = { addCommand = function() end }, services_lang = { get = function() return "" end },
    services_crews = { pullIn = function() end }, services_discord = nil,
    communications_tx = { ALL_PLAYERS = -1, sendToPlayer = function() end },
    communications_rx = { addHandler = function() end },
    utils_async = { delayTask = function() end, removeTask = function() end },
    LogError = function(s) error(s) end,
}
local grid = loadModule("services/escortGrid.lua", setmetatable(gridEnv, { __index = _G }))
local function participantSet(list)
    local t = Table(); for _, p in ipairs(list) do t[p.playerID] = p end; return t
end
local function freshBoard(account, sort) return loadModule("dao/escortLeaderboard.lua").board(account, 1, sort) end
local function stubSession(id, list, starter)
    return { id = id, state = "ESCORT", startedAt = 10, starterID = starter,
        winner = nil, winReason = nil, settings = { winCondition = "timed", roundDurationSec = 200,
            gridReadyTimeout = 20, gridTimeout = 40 }, participants = participantSet(list),
        arenaSnapshot = { deliverySpawns = { {} }, interceptionSpawns = { {} } },
        arena = { deliverySpawns = { {} }, interceptionSpawns = { {} } },
        delivery = nil, cargoPlayerID = nil }
end

connect(5, "Delta", "account-D", false)
connect(6, "Echo", "account-E", false)
local integrationID = "escort-real-grid-disconnect-001"
local d = { playerID = 5, playerName = "Delta", team = "delivery", isCargo = false, eliminated = false }
local e = { playerID = 6, playerName = "Echo", team = "interception", isCargo = false, eliminated = false }
service.captureMatchParticipant(integrationID, d); service.captureMatchParticipant(integrationID, e)
local real = stubSession(integrationID, { d, e }, 5); grid.sessions[integrationID] = real
service.captureDisconnect(6)
grid.onPlayerDisconnect(6)
check("real grid disconnect path produces its existing team-wipeout winner", real.state == "FINISHED" and
    real.winner == "delivery" and real.winReason == "interceptionWipedOut")
check("real grid final path records authenticated winner and disconnected loss",
    freshBoard("account-D", "wins").mine.wins == 1 and freshBoard("account-E", "wins").mine.games == 1 and
    freshBoard("account-E", "wins").mine.wins == 0)

connect(7, "Foxtrot", "account-F", false)
local debugRoundID = "escort-real-grid-debug-001"
local fp = { playerID = 7, playerName = "Foxtrot", team = "delivery", isCargo = true }
service.captureMatchParticipant(debugRoundID, fp)
local debugRound = stubSession(debugRoundID, { fp }, 7); debugRound.debugSolo = true; grid.sessions[debugRoundID] = debugRound
grid.chatEscort({ sender = { playerName = "Foxtrot", lang = "en" }, senderID = 7 }, { "debug", "finish", "delivery" })
check("real grid debug finish excluded", debugRound.state == "FINISHED" and freshBoard("account-F", "wins").mine == nil)

local cancelRoundID = "escort-real-grid-cancel-001"
local cp = { playerID = 2, playerName = "Bravo", team = nil, isCargo = false }
local cancelRound = stubSession(cancelRoundID, { cp }, 2); cancelRound.state = "LOBBY"; cancelRound.startedAt = nil
grid.sessions[cancelRoundID] = cancelRound
grid.escortCancel({ sender = { playerName = "Bravo" }, senderID = 2 }, cancelRoundID)
check("real grid lobby cancel removes session without result", grid.sessions[cancelRoundID] == nil and
    dao.recordMatch(cancelRoundID, {}) == false)

print(string.format("PASS Escort leaderboard persistence/auth/integration regression (%d assertions)", checks))
