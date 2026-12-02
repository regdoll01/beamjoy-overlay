-- Persistent Escort-only match ledger. Never share the Football namespace or use identity as a path.
local M = { dependencies = { "dao_main" } }
local MATCHES = "escortLeaderboard/matches"
local loaded, totals, names = false, {}, {}
local ranked, rankedSort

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

local function matchPath(sessionId)
    if type(sessionId) ~= "string" or #sessionId < 8 or #sessionId > 80 or
        not sessionId:match("^[%w%-]+$") then return nil end
    return MATCHES .. "/" .. sessionId .. ".json"
end

local function cleanName(name)
    if type(name) ~= "string" or #name == 0 or #name > 96 or name:find("%c") then return nil end
    return name
end

local function directory(path)
    local full = dao_main.getDbPath() .. "/" .. path
    if not FS.Exists(full) then FS.CreateDirectory(full) end
    return full
end

local function load()
    if loaded then return true end
    directory("escortLeaderboard")
    local dir = directory(MATCHES)
    local files = FS.ListFiles(dir)
    if type(files) ~= "table" then
        LogError("dao_escortLeaderboard: unable to list match ledger")
        return false
    end
    local nextTotals, nextNames = {}, {}
    for _, filename in pairs(files) do
        if type(filename) == "string" and filename:match("^[%w%-]+%.json$") then
            local row = dao_main.get(MATCHES .. "/" .. filename)
            if type(row) ~= "table" or matchPath(row.sessionId) ~= MATCHES .. "/" .. filename or
                type(row.players) ~= "table" then
                LogError("dao_escortLeaderboard: invalid match event " .. filename)
            else
                local seen = {}
                for _, player in ipairs(row.players) do
                    if type(player) == "table" then
                        local id, name = validID(player.beammpID), cleanName(player.name)
                        local outcome = player.outcome
                        if id and name and not seen[id] and
                            (outcome == "win" or outcome == "loss" or outcome == "draw") then
                            seen[id] = true
                            local s = nextTotals[id] or { games = 0, wins = 0, losses = 0, draws = 0 }
                            s.games = s.games + 1
                            if outcome == "win" then s.wins = s.wins + 1
                            elseif outcome == "loss" then s.losses = s.losses + 1
                            else s.draws = s.draws + 1 end
                            nextTotals[id], nextNames[id] = s, name
                        end
                    end
                end
            end
        end
    end
    totals, names, loaded = nextTotals, nextNames, true
    return true
end

-- An immutable server-final snapshot, one file per Escort session; retries/restarts cannot double it.
local function recordMatch(sessionId, players)
    local path = matchPath(sessionId)
    if not path or type(players) ~= "table" or not load() then return false end
    if FS.Exists(dao_main.getDbPath() .. "/" .. path) then return false end
    local clean, seen = {}, {}
    for _, p in ipairs(players) do
        if type(p) == "table" then
            local id, name = validID(p.beammpID), cleanName(p.name)
            local outcome = p.outcome
            if id and name and not seen[id] and
                (outcome == "win" or outcome == "loss" or outcome == "draw") then
                seen[id] = true
                clean[#clean + 1] = { beammpID = id, name = name, outcome = outcome }
            end
        end
    end
    if #clean == 0 then return false end
    dao_main.save(path, { sessionId = sessionId, players = clean })
    local saved = dao_main.get(path)
    if type(saved) ~= "table" or saved.sessionId ~= sessionId or type(saved.players) ~= "table" then
        LogError("dao_escortLeaderboard: could not persist " .. path)
        return false
    end
    for _, p in ipairs(clean) do
        local s = totals[p.beammpID] or { games = 0, wins = 0, losses = 0, draws = 0 }
        s.games = s.games + 1
        if p.outcome == "win" then s.wins = s.wins + 1
        elseif p.outcome == "loss" then s.losses = s.losses + 1
        else s.draws = s.draws + 1 end
        totals[p.beammpID], names[p.beammpID] = s, p.name
    end
    ranked, rankedSort = nil, nil
    return true
end

local function updateName(beammpID, name)
    local id = validID(beammpID)
    name = cleanName(name)
    if not id or not name or not load() or not totals[id] then return false end
    if names[id] == name then return true end
    names[id] = name
    ranked, rankedSort = nil, nil
    return true
end

local SORTS = { wins = true, games = true, rate = true }
local function board(beammpID, page, sort)
    if not load() then return nil end
    page = tonumber(page)
    if not page or page ~= page or page == math.huge or page == -math.huge then page = 1 end
    page = math.max(1, math.min(1000, math.floor(page)))
    sort = SORTS[sort] and sort or "wins"
    if not ranked or rankedSort ~= sort then
        ranked = {}
        for id, s in pairs(totals) do
            if validID(id) then
                ranked[#ranked + 1] = { id = id, name = names[id] or "Player", wins = s.wins,
                    games = s.games, rate = s.games > 0 and s.wins / s.games or nil }
            end
        end
        table.sort(ranked, function(a, b)
            local av, bv = a[sort], b[sort]
            if av == nil then return false end
            if bv == nil then return true end
            if av ~= bv then return av > bv end
            if a.wins ~= b.wins then return a.wins > b.wins end
            if a.games ~= b.games then return a.games > b.games end
            if a.name:lower() ~= b.name:lower() then return a.name:lower() < b.name:lower() end
            return a.id < b.id
        end)
        rankedSort = sort
    end
    local me, rows, mine = validID(beammpID), {}, nil
    local size, count = 50, #ranked
    for i, p in ipairs(ranked) do
        local row = { rank = i, name = p.name, wins = p.wins, games = p.games, rate = p.rate, you = p.id == me }
        if i >= (page - 1) * size + 1 and i <= page * size then rows[#rows + 1] = row end
        if row.you then mine = row end
    end
    return { sort = sort, page = page, size = size, pages = math.max(1, math.min(1000, math.ceil(count / size))),
        players = count, rows = rows, mine = mine }
end

M.validID = validID
M.recordMatch = recordMatch
M.updateName = updateName
M.board = board
return M
