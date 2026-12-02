--- Crew auto-enrolment adapter for Avalanche's single server-wide lobby.
--- Call after the host has been added, with the actual validated avalancheJoin handler.
local M = {}

--- Join online, free crewmates through Avalanche's own authoritative join handler.
--- `joinFn` is normally services_avalanche.avalancheJoin; passing it in avoids
--- duplicating capacity, map and sender validation here.
---@param ctxt BJSContext create request context (host is ctxt.sender)
---@param joinFn fun(ctxt:BJSContext, sessionId:any)
---@param sessionId any newly-created session id
function M.joinCreatedLobby(ctxt, joinFn, sessionId)
    if type(ctxt) ~= "table" or not ctxt.sender or type(joinFn) ~= "function" or sessionId == nil then return end
    local crews = services_crews
    if not crews or type(crews.crewOf) ~= "function" then return end
    local crew = crews.crewOf(ctxt.senderID)
    if not crew or crew.leader ~= ctxt.sender.playerName then return end

    local joined = 1 -- the host was already added by avalancheCreate
    for _, name in ipairs(crew.members or {}) do
        if joined >= 5 then break end -- all Avalanche tracks currently cap at five, host included
        if name ~= crew.leader then
            local player = services_players.players[name]
            if player and not services_lobbyInvites.isBusy(player.playerID) then
                local joinContext = InitContext(player.playerID)
                joinFn(joinContext, sessionId)
                -- lobbyInvites' native activity recognizer includes Avalanche. A rejected join
                -- stays free and does not consume one of the remaining slots.
                if services_lobbyInvites.isBusy(player.playerID) then joined = joined + 1 end
            end
        end
    end
end

return M
