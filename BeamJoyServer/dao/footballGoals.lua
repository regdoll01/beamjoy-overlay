-- Football-only, map-independent append-only goal ledger. One accepted goal = one file, keyed by
-- session UUID and PRE-reset ball epoch. A retry (including after restart) cannot add it twice.
-- No player name, BeamMP ID or client-provided string is ever used as a file path.
local M = { dependencies = { "dao_main" } }
local EVENTS = "footballGoals/events"
local MATCHES = "footballGoals/matches"
local NAMES = "footballGoals/names"
local loaded, totals, matchTotals, names = false, {}, {}, {}
local ranked, ranks, rankedSort = nil, nil, nil

local function validID(id)
    if type(id) == "number" then
        if id ~= id or id < 1 or id % 1 ~= 0 or id == math.huge or
            id > 9007199254740991 then return nil end
        id = tostring(id)
    end
    if type(id) ~= "string" or #id == 0 or #id > 128 or id:find("%s") or id:find("%c") or
        ({ ["0"] = true, ["nil"] = true, ["null"] = true, ["false"] = true,
            ["undefined"] = true, ["guest"] = true })[id:lower()] then return nil end
    -- Keep the full opaque ID as the logical key. Never collapse IDs through tonumber().
    return id
end

local function eventPath(sessionId, epoch)
    if type(sessionId) ~= "string" or #sessionId < 8 or #sessionId > 80 or
        not sessionId:match("^[%w%-]+$") then return nil end
    if type(epoch) ~= "number" or epoch ~= epoch or epoch < 1 or
        epoch > 1000000000 or epoch % 1 ~= 0 then return nil end
    return EVENTS .. "/" .. sessionId .. "-" .. tostring(epoch) .. ".json"
end

local function matchPath(sessionId)
    if type(sessionId) ~= "string" or #sessionId < 8 or #sessionId > 80 or
        not sessionId:match("^[%w%-]+$") then return nil end
    return MATCHES .. "/" .. sessionId .. ".json"
end

local function namePath(id)
    local bytes = {}
    for i = 1, #id do bytes[i] = string.format("%02x", id:byte(i)) end
    return NAMES .. "/" .. table.concat(bytes) .. ".json"
end

local function cleanName(value)
    if type(value) ~= "string" or #value == 0 or #value > 96 or value:find("%c") then return nil end
    return value
end

local function directory(path)
    local full = dao_main.getDbPath() .. "/" .. path
    if not FS.Exists(full) then FS.CreateDirectory(full) end
    return full
end

local function load()
    if loaded then return true end
    directory("footballGoals")
    local eventDir = directory(EVENTS)
    local matchDir = directory(MATCHES)
    local nameDir = directory(NAMES)
    -- Do not expose a partial board if listing failed. Never silently turn corrupt data into zero.
    local eventFiles = FS.ListFiles(eventDir)
    local matchFiles = FS.ListFiles(matchDir)
    local nameFiles = FS.ListFiles(nameDir)
    if type(eventFiles) ~= "table" or type(matchFiles) ~= "table" or type(nameFiles) ~= "table" then
        LogError("dao_footballGoals: unable to list leaderboard ledger")
        return false
    end
    local nextTotals, nextMatchTotals, nextNames = {}, {}, {}
    for _, filename in pairs(eventFiles) do
        if type(filename) == "string" and filename:match("^[%w%-]+%.json$") then
            local row = dao_main.get(EVENTS .. "/" .. filename)
            local id = type(row) == "table" and validID(row.beammpID)
            if id and eventPath(row.sessionId, row.epoch) == EVENTS .. "/" .. filename then
                nextTotals[id] = (nextTotals[id] or 0) + 1
                if cleanName(row.name) then nextNames[id] = row.name end
            else
                LogError("dao_footballGoals: invalid goal event " .. filename)
            end
        end
    end
    for _, filename in pairs(matchFiles) do
        if type(filename) == "string" and filename:match("^[%w%-]+%.json$") then
            local row = dao_main.get(MATCHES .. "/" .. filename)
            if type(row) ~= "table" or matchPath(row.sessionId) ~= MATCHES .. "/" .. filename or
                type(row.players) ~= "table" then
                LogError("dao_footballGoals: invalid match event " .. filename)
            else
                local seen = {}
                for _, player in ipairs(row.players) do
                    if type(player) == "table" then
                        local id = validID(player.beammpID)
                        local outcome = player.outcome
                        if outcome ~= "win" and outcome ~= "loss" and outcome ~= "draw" then
                            outcome = player.won and "win" or "loss"
                        end
                        if id and not seen[id] and cleanName(player.name) and
                            (outcome == "win" or outcome == "loss" or outcome == "draw") then
                            seen[id] = true
                            local stats = nextMatchTotals[id] or { games = 0, wins = 0, losses = 0, draws = 0 }
                            stats.games = stats.games + 1
                            if outcome == "win" then stats.wins = stats.wins + 1
                            elseif outcome == "loss" then stats.losses = stats.losses + 1
                            else stats.draws = stats.draws + 1 end
                            nextMatchTotals[id] = stats
                            nextNames[id] = player.name
                        end
                    end
                end
            end
        end
    end
    for _, filename in pairs(nameFiles) do
        if type(filename) == "string" and filename:match("^[0-9a-f]+%.json$") then
            local row = dao_main.get(NAMES .. "/" .. filename)
            local id = type(row) == "table" and validID(row.beammpID)
            if id and (nextTotals[id] or nextMatchTotals[id]) and namePath(id) == NAMES .. "/" .. filename and cleanName(row.name) then
                nextNames[id] = row.name
            end
        end
    end
    totals, matchTotals, names, loaded = nextTotals, nextMatchTotals, nextNames, true
    return true
end

-- Name is a display cache, not an identity or a goal. A rename does not modify the event ledger.
local function updateName(beammpID, name)
    local id = validID(beammpID)
    name = cleanName(name)
    if not id or not name or not load() or (not totals[id] and not matchTotals[id]) then return false end
    if names[id] == name then return true end
    names[id] = name
    ranked, ranks, rankedSort = nil, nil, nil
    dao_main.save(namePath(id), { beammpID = id, name = name })
    return true
end

local function record(sessionId, epoch, beammpID, name)
    local id = validID(beammpID)
    local path = eventPath(sessionId, epoch)
    name = cleanName(name)
    if not id or not path or not name or not load() then return false end
    -- Existing file wins even if malformed: never overwrite uncertain history.
    if FS.Exists(dao_main.getDbPath() .. "/" .. path) then return false end
    dao_main.save(path, { sessionId = sessionId, epoch = epoch, beammpID = id, name = name })
    local saved = dao_main.get(path)
    if type(saved) ~= "table" or saved.sessionId ~= sessionId or saved.epoch ~= epoch or
        saved.beammpID ~= id then
        LogError("dao_footballGoals: could not persist " .. path)
        return false
    end
    totals[id] = (totals[id] or 0) + 1
    ranked, ranks, rankedSort = nil, nil, nil
    updateName(id, name)
    return true
end

-- One immutable completion snapshot per session makes retries and process restarts safe.
local function recordMatch(sessionId, players)
    local path = matchPath(sessionId)
    if not path or type(players) ~= "table" or not load() then return false end
    if FS.Exists(dao_main.getDbPath() .. "/" .. path) then return false end
    local clean, seen = {}, {}
    for _, player in ipairs(players) do
        if type(player) == "table" then
            local id, name = validID(player.beammpID), cleanName(player.name)
            local outcome = player.outcome or (type(player.won) == "boolean" and (player.won and "win" or "loss"))
            if id and name and (outcome == "win" or outcome == "loss" or outcome == "draw") and not seen[id] then
                seen[id] = true
                clean[#clean + 1] = { beammpID = id, name = name, outcome = outcome }
            end
        end
    end
    if #clean == 0 then return false end
    dao_main.save(path, { sessionId = sessionId, players = clean })
    local saved = dao_main.get(path)
    if type(saved) ~= "table" or saved.sessionId ~= sessionId or type(saved.players) ~= "table" then
        LogError("dao_footballGoals: could not persist " .. path)
        return false
    end
    for _, player in ipairs(clean) do
        local stats = matchTotals[player.beammpID] or { games = 0, wins = 0, losses = 0, draws = 0 }
        stats.games = stats.games + 1
        if player.outcome == "win" then stats.wins = stats.wins + 1
        elseif player.outcome == "loss" then stats.losses = stats.losses + 1
        else stats.draws = stats.draws + 1 end
        matchTotals[player.beammpID] = stats
        names[player.beammpID] = player.name
    end
    ranked, ranks, rankedSort = nil, nil, nil
    return true
end

-- Every request sorts only aggregate account totals, never the individual event files.
-- Numeric rank, then case-folded display name, then opaque account key for deterministic ties.
local SORTS = { goals = true, wins = true, games = true, rate = true }

local function board(beammpID, page, sort)
    if not load() then return nil end
    page = tonumber(page)
    if not page or page ~= page or page == math.huge or page == -math.huge then page = 1 end
    page = math.max(1, math.min(1000, math.floor(page)))
    sort = SORTS[sort] and sort or "goals"
    if not ranked or rankedSort ~= sort then
        ranked, ranks = {}, {}
        local all = {}
        for id in pairs(totals) do all[id] = true end
        for id in pairs(matchTotals) do all[id] = true end
        for id in pairs(all) do
            local matches = matchTotals[id] or { games = 0, wins = 0, losses = 0, draws = 0 }
            if validID(id) then
                ranked[#ranked + 1] = { id = id, name = names[id] or "Player", goals = totals[id] or 0,
                    wins = matches.wins, games = matches.games,
                    rate = matches.games > 0 and matches.wins / matches.games or nil }
            end
        end
        table.sort(ranked, function(a, b)
            local av, bv = a[sort], b[sort]
            if av == nil then return false end
            if bv == nil then return true end
            if av ~= bv then return av > bv end
            if a.wins ~= b.wins then return a.wins > b.wins end
            if a.games ~= b.games then return a.games > b.games end
            if a.goals ~= b.goals then return a.goals > b.goals end
            if a.name:lower() ~= b.name:lower() then return a.name:lower() < b.name:lower() end
            return a.id < b.id
        end)
        for i, row in ipairs(ranked) do ranks[row.id] = i end
        rankedSort = sort
    end
    local me = validID(beammpID)
    local size, count = 50, #ranked
    local result = { page = page, size = size, sort = sort, players = count,
        pages = math.max(1, math.min(1000, math.ceil(count / size))), rows = {} }
    local function public(i)
        local row = ranked[i]
        return { rank = i, name = row.name, goals = row.goals, wins = row.wins, games = row.games,
            rate = row.rate, you = row.id == me }
    end
    for i = (page - 1) * size + 1, math.min(page * size, count) do
        result.rows[#result.rows + 1] = public(i)
    end
    if me and ranks[me] then result.mine = public(ranks[me]) end
    return result
end

M.validID = validID
M.record = record
M.recordMatch = recordMatch
M.updateName = updateName
M.board = board
return M
