local M = {}

function M.new()
    local cleanup = {}
    -- A slot outlives its lobby while a connected client still owns its geometry.
    local slotCleanup, playerCleanup, cleanupReceipts = {}, {}, {}
    local cleanupSequence = 0

    function cleanup.require(session, playerID)
        if session.cleanupPending[playerID] then return end
        cleanupSequence = cleanupSequence + 1
        local cleanup = { session = session, round = session.round or 0, ticket = cleanupSequence }
        session.cleanupPending[playerID] = cleanup
        playerCleanup[playerID] = cleanup
        slotCleanup[session.slot] = session
    end

    local function release(playerID, cleanup)
        local session = cleanup.session
        playerCleanup[playerID], session.cleanupPending[playerID] = nil, nil
        if not next(session.cleanupPending) then slotCleanup[session.slot] = nil end
    end

    local function matchesCleanup(cleanup, sessionId, round)
        return cleanup and cleanup.session.id == sessionId and cleanup.round == round
    end

    function cleanup.awaiting(playerID)
        return playerCleanup[playerID] ~= nil
    end

    function cleanup.holdsSlot(slot)
        return slotCleanup[slot] ~= nil
    end

    function cleanup.knows(playerID, sessionId, round)
        return matchesCleanup(playerCleanup[playerID], sessionId, round)
            or matchesCleanup(cleanupReceipts[playerID], sessionId, round)
    end

    function cleanup.snapshot(session, playerID)
        local ticket = playerCleanup[playerID]
        local pending = session and session.phase == "LOBBY" and next(session.cleanupPending) ~= nil or false
        if not ticket and pending then
            local receipt = cleanupReceipts[playerID]
            if receipt and receipt.session == session and receipt.round == (session.round or 0) then
                ticket = receipt
            end
        end
        return ticket, pending
    end

    function cleanup.acknowledge(playerID, sessionId, round, ticket)
        local pending = playerCleanup[playerID]
        if not matchesCleanup(pending, sessionId, round) or pending.ticket ~= ticket then
            local receipt = cleanupReceipts[playerID]
            return nil, matchesCleanup(receipt, sessionId, round) and receipt.ticket == ticket
        end
        release(playerID, pending)
        cleanupReceipts[playerID] = pending
        return pending.session
    end

    function cleanup.disconnect(playerID)
        local pending = playerCleanup[playerID]
        if pending then release(playerID, pending) end
        cleanupReceipts[playerID] = nil
        return pending
    end

    function cleanup.clear()
        slotCleanup, playerCleanup, cleanupReceipts = {}, {}, {}
    end

    return cleanup
end

return M
