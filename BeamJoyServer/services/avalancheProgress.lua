local M = {}

local PROGRESS_RATE_LIMIT_MS = 220
local PROGRESS_MAX_PER_SECOND = 4
local PROGRESS_MAX_DISTANCE = 100000

local function isFiniteNumber(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function clearParticipantProgress(participant)
    participant.progress = nil
    participant.distanceToFinish = nil
    participant.rank = nil
    participant.tied = nil
    participant.lastProgressAtMs = nil
    participant.progressWindowSec = nil
    participant.progressWindowCount = nil
end

function M.clearRoundProgress(session)
    if not session then return end
    session.lastProgressBroadcastSec = nil
    for _, participant in pairs(session.participants or {}) do
        clearParticipantProgress(participant)
    end
end

local function progressBucket(progress)
    return math.floor(progress * 1000 + 0.5)
end

function M.computeRanks(session)
    local previous = {}
    local ranked = {}
    for id, participant in pairs(session and session.participants or {}) do
        previous[id] = { rank = participant.rank, tied = participant.tied }
        participant.rank = nil
        participant.tied = nil
        if isFiniteNumber(participant.progress) and participant.progress >= 0 and participant.progress <= 1
            and isFiniteNumber(participant.distanceToFinish) and participant.distanceToFinish >= 0 then
            ranked[#ranked + 1] = participant
        end
    end
    table.sort(ranked, function(a, b)
        local bucketA, bucketB = progressBucket(a.progress), progressBucket(b.progress)
        if bucketA ~= bucketB then return bucketA > bucketB end
        return a.playerID < b.playerID
    end)
    local index = 1
    while index <= #ranked do
        local bucket = progressBucket(ranked[index].progress)
        local groupEnd = index
        while groupEnd + 1 <= #ranked and progressBucket(ranked[groupEnd + 1].progress) == bucket do
            groupEnd = groupEnd + 1
        end
        local isTie = groupEnd > index
        for pos = index, groupEnd do
            ranked[pos].rank = index
            ranked[pos].tied = isTie
        end
        index = groupEnd + 1
    end
    local changed = false
    for id, participant in pairs(session and session.participants or {}) do
        local prev = previous[id]
        if prev.rank ~= participant.rank or prev.tied ~= participant.tied then
            changed = true
        end
    end
    return #ranked, changed
end

function M.submit(session, participant, progress, distanceToFinish)
    local pct = tonumber(progress)
    local dist = tonumber(distanceToFinish)
    if not isFiniteNumber(pct) or pct < 0 or pct > 1
        or not isFiniteNumber(dist) or dist < 0 or dist > PROGRESS_MAX_DISTANCE then
        return false
    end
    local nowSec = os.time()
    local nowMs
    if type(GetCurrentTimeMillis) == "function" then
        local ok, value = pcall(GetCurrentTimeMillis)
        if ok and isFiniteNumber(value) then nowMs = value end
    end
    if nowMs and participant.lastProgressAtMs ~= nil and nowMs - participant.lastProgressAtMs < PROGRESS_RATE_LIMIT_MS then
        return false
    end
    if participant.progressWindowSec == nowSec then
        if (participant.progressWindowCount or 0) >= PROGRESS_MAX_PER_SECOND then return false end
        participant.progressWindowCount = (participant.progressWindowCount or 0) + 1
    else
        participant.progressWindowSec = nowSec
        participant.progressWindowCount = 1
    end
    if nowMs then participant.lastProgressAtMs = nowMs end
    participant.progress = pct
    participant.distanceToFinish = dist
    local _, ranksChanged = M.computeRanks(session)
    if ranksChanged or session.lastProgressBroadcastSec ~= nowSec then
        session.lastProgressBroadcastSec = nowSec
        return true, true
    end
    return true
end

function M.finish(session, participant, elapsedMs)
    elapsedMs = tonumber(elapsedMs)
    if not elapsedMs or elapsedMs ~= elapsedMs or elapsedMs < 0 or elapsedMs > 3600000 then return end
    participant.status = "FINISHED"
    session.winner = { playerID = participant.playerID, playerName = participant.playerName }
    session.winnerTimeMs = math.floor(elapsedMs)
    return true
end

return M
