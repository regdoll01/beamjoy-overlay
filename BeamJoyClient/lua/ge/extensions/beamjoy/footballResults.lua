--- Football's results notice is independent of the gameplay runner. The communications bus
--- dispatches footballSessionUpdate to multiple subscribers; it does not guarantee their order.
--- The UI cache receives the same FINISHED snapshot through beamjoy_football's BJFootballSession.
local M = {
    dependencies = { "beamjoy_communications", "beamjoy_notices", "beamjoy_lang" },
    notified = {},
}

local function onSessionUpdate(session)
    if type(session) ~= "table" or session.state ~= "FINISHED" or
        type(session.id) ~= "string" or M.notified[session.id] then return end
    M.notified[session.id] = true

    -- `winner` is a team number (1/2) or "draw". A draw has no winner name, so the existing
    -- noWinner notice heading is used instead of claiming a person/team won.
    local team = tonumber(session.winner)
    local winnerLabel = (team == 1 or team == 2) and
        beamjoy_lang.translate("beamjoy.window.main.tabs.football.team." .. tostring(team)) or nil
    beamjoy_notices.results("football", session.id, winnerLabel, session.arenaName)
end

local function onInit()
    beamjoy_communications.addHandler("footballSessionUpdate", onSessionUpdate)
end

local function onServerLeave()
    M.notified = {}
end

M.onInit = onInit
M.onServerLeave = onServerLeave
M.onExtensionUnloaded = onServerLeave
M.onSessionUpdate = onSessionUpdate

return M
