-- Persistent, finish-only Avalanche ledger. Account identifiers occur only in JSON content.
local M = { dependencies = { "dao_main" } }
local ROUNDS = "avalancheLeaderboard/rounds"
local TRACKS = { Bumps = true, ["Straight Up"] = true }
local DIFFICULTIES = { easy = true, medium = true, hard = true }
local loaded, events, names = false, {}, {}

local function validID(id)
    if type(id) == "number" then
        if id ~= id or id < 1 or id % 1 ~= 0 or id == math.huge or id > 9007199254740991 then return nil end
        id = tostring(id)
    end
    if type(id) ~= "string" or #id == 0 or #id > 128 or id:find("%s") or id:find("%c") or
        ({ ["0"] = true, ["nil"] = true, ["null"] = true, ["false"] = true,
            ["undefined"] = true, ["guest"] = true })[id:lower()] then return nil end
    return id
end

local function cleanName(name)
    if type(name) ~= "string" or #name == 0 or #name > 96 or name:find("%c") then return nil end
    return name
end

local function eventPath(sessionId, round)
    if type(sessionId) ~= "string" or #sessionId < 8 or #sessionId > 80 or
        not sessionId:match("^[%w%-]+$") or type(round) ~= "number" or round % 1 ~= 0 or
        round < 1 or round > 1000000 then return nil end
    return ROUNDS .. "/" .. sessionId .. "-" .. round .. ".json"
end

local function validEvent(row, path)
    if type(row) ~= "table" or row.schemaVersion ~= 1 or eventPath(row.sessionId, row.round) ~= path or
        not TRACKS[row.trackId] or not DIFFICULTIES[row.difficulty] or not validID(row.beammpID) or
        not cleanName(row.name) or type(row.elapsedMs) ~= "number" or row.elapsedMs % 1 ~= 0 or
        row.elapsedMs < 0 or row.elapsedMs > 3600000 then return false end
    return true
end

local function directory(path)
    local full = dao_main.getDbPath() .. "/" .. path
    if not FS.Exists(full) then FS.CreateDirectory(full) end
    return full
end

local function load()
    if loaded then return true end
    directory("avalancheLeaderboard")
    local ok, files = pcall(FS.ListFiles, directory(ROUNDS))
    if not ok or type(files) ~= "table" then
        LogError("dao_avalancheLeaderboard: unable to list round ledger")
        return false
    end
    local nextEvents, nextNames = {}, {}
    local filenames = {}
    for _, filename in pairs(files) do
        if type(filename) == "string" then filenames[#filenames + 1] = filename end
    end
    table.sort(filenames)
    for _, filename in ipairs(filenames) do
        if type(filename) == "string" and filename:match("^[%w%-]+%.json$") then
            local path = ROUNDS .. "/" .. filename
            local readOk, row = pcall(dao_main.get, path)
            if not readOk or not validEvent(row, path) then
                LogError("dao_avalancheLeaderboard: invalid round event " .. filename)
            else
                nextEvents[#nextEvents + 1] = row
                nextNames[row.beammpID] = row.name
            end
        end
    end
    events, names, loaded = nextEvents, nextNames, true
    return true
end

local function recordRound(row)
    if type(row) ~= "table" then return false end
    local path = eventPath(row.sessionId, row.round)
    if not path or not validEvent(row, path) or not load() then return false end
    if FS.Exists(dao_main.getDbPath() .. "/" .. path) then return false end
    local clean = { schemaVersion = 1, sessionId = row.sessionId, round = row.round,
        trackId = row.trackId, difficulty = row.difficulty, elapsedMs = row.elapsedMs,
        beammpID = row.beammpID, name = row.name }
    local savedOk = pcall(dao_main.save, path, clean)
    local readOk, saved = pcall(dao_main.get, path)
    if not savedOk or not readOk or not validEvent(saved, path) or saved.trackId ~= clean.trackId or
        saved.difficulty ~= clean.difficulty or saved.elapsedMs ~= clean.elapsedMs or
        saved.beammpID ~= clean.beammpID or saved.name ~= clean.name then
        LogError("dao_avalancheLeaderboard: could not persist " .. path)
        return false
    end
    events[#events + 1] = clean
    names[clean.beammpID] = clean.name
    return true
end

local function updateName(id, name)
    id, name = validID(id), cleanName(name)
    if not id or not name or not load() or not names[id] then return false end
    names[id] = name
    return true
end

local function board(id, page, sort, trackId)
    if not load() then return nil end
    if trackId ~= nil and trackId ~= "" and not TRACKS[trackId] then return nil end
    if trackId == "" then trackId = nil end
    sort = sort == "bestTime" and "bestTime" or "finishes"
    page = tonumber(page)
    if not page or page ~= page or page == math.huge or page == -math.huge then page = 1 end
    page = math.max(1, math.min(1000, math.floor(page)))
    local totals, ranked = {}, {}
    for _, event in ipairs(events) do
        if not trackId or event.trackId == trackId then
            local s = totals[event.beammpID] or { id = event.beammpID, finishes = 0 }
            s.finishes = s.finishes + 1
            if not s.bestTimeMs or event.elapsedMs < s.bestTimeMs or
                (event.elapsedMs == s.bestTimeMs and event.trackId < s.bestTrackId) then
                s.bestTimeMs, s.bestTrackId = event.elapsedMs, event.trackId
            end
            totals[event.beammpID] = s
        end
    end
    for _, s in pairs(totals) do
        s.name = names[s.id] or "Player"
        ranked[#ranked + 1] = s
    end
    table.sort(ranked, function(a, b)
        if sort == "finishes" then
            if a.finishes ~= b.finishes then return a.finishes > b.finishes end
            if a.bestTimeMs ~= b.bestTimeMs then return a.bestTimeMs < b.bestTimeMs end
        else
            if a.bestTimeMs ~= b.bestTimeMs then return a.bestTimeMs < b.bestTimeMs end
            if a.finishes ~= b.finishes then return a.finishes > b.finishes end
        end
        if a.name:lower() ~= b.name:lower() then return a.name:lower() < b.name:lower() end
        return a.id < b.id
    end)
    local rows, mine, me = {}, nil, validID(id)
    for rank, s in ipairs(ranked) do
        local row = { rank = rank, name = s.name, finishes = s.finishes,
            bestTimeMs = s.bestTimeMs, bestTrackId = s.bestTrackId, you = me == s.id }
        if rank > (page - 1) * 50 and rank <= page * 50 then rows[#rows + 1] = row end
        if row.you then mine = row end
    end
    return { page = page, sort = sort, trackId = trackId, size = 50,
        pages = math.max(1, math.min(1000, math.ceil(#ranked / 50))), players = #ranked,
        rows = rows, mine = mine, availableTracks = { "Bumps", "Straight Up" } }
end

M.validID, M.recordRound, M.updateName, M.board = validID, recordRound, updateName, board
return M
