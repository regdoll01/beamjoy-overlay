local M = {}

local pendingSinceMs = {}
local pendingSinceCount = 0
local pendingSinceSequence = 0
local activeDiagnosticScope
local activeDiagnosticScopeKey
-- ==== Validation, catalog lookup & bounded diagnostics ====
local function diagnosticKey(...)
    local encoded = {}
    for index = 1, select("#", ...) do
        local value = select(index, ...)
        local rendered = value == nil and "-" or tostring(value)
        encoded[index] = tostring(#rendered) .. ":" .. rendered
    end
    return table.concat(encoded, "|")
end
function M.clearPendingSince(scopeKey)
    for key, entry in pairs(pendingSinceMs) do
        if scopeKey == nil or entry.scopeKey == scopeKey then
            pendingSinceMs[key] = nil
            pendingSinceCount = math.max(0, pendingSinceCount - 1)
        end
    end
end
local function pendingDiagnosticIdentity(context)
    local scope = activeDiagnosticScope or {}
    local identity = {
        reason = context.reason,
        sessionId = context.sessionId or scope.sessionId,
        round = context.round or scope.round,
        epoch = context.epoch or scope.epoch,
        poolGeneration = context.poolGeneration or scope.poolGeneration,
        generation = context.generation,
        vid = context.vid,
        slot = context.index or context.slot,
    }
    identity.scopeKey = diagnosticKey(identity.sessionId, identity.round, identity.epoch,
        identity.poolGeneration)
    identity.baseKey = diagnosticKey(identity.reason, identity.sessionId, identity.round,
        identity.epoch, identity.poolGeneration, identity.vid, identity.slot)
    identity.key = diagnosticKey(identity.reason, identity.sessionId, identity.round,
        identity.epoch, identity.poolGeneration, identity.generation, identity.vid, identity.slot)
    return identity
end
local function evictOldestPendingSince()
    local oldestKey, oldestSequence
    for key, entry in pairs(pendingSinceMs) do
        if oldestSequence == nil or entry.sequence < oldestSequence then
            oldestKey, oldestSequence = key, entry.sequence
        end
    end
    if oldestKey then
        pendingSinceMs[oldestKey] = nil
        pendingSinceCount = math.max(0, pendingSinceCount - 1)
    end
end
function M.status(code)
    return { code = code }
end
function M.diagnostic(code, context)
    if type(context) == "table" and type(context.reason) == "string" then
        local identity = pendingDiagnosticIdentity(context)
        for key, entry in pairs(pendingSinceMs) do
            if entry.baseKey == identity.baseKey and key ~= identity.key then
                pendingSinceMs[key] = nil
                pendingSinceCount = math.max(0, pendingSinceCount - 1)
            end
        end
        for field, value in pairs({ sessionId = identity.sessionId, round = identity.round,
            epoch = identity.epoch, poolGeneration = identity.poolGeneration }) do
            if context[field] == nil and value ~= nil then context[field] = value end
        end
        local now
        if type(GetCurrentTimeMillis) == "function" then
            local ok, value = pcall(GetCurrentTimeMillis)
            if ok then now = value end
        end
        if type(now) == "number" and now == now and now ~= math.huge and now ~= -math.huge then
            local entry = pendingSinceMs[identity.key]
            if code == "prop_sync_pending" then
                if not entry then
                    if pendingSinceCount >= 64 then evictOldestPendingSince() end
                    pendingSinceSequence = pendingSinceSequence + 1
                    entry = { started = now, sequence = pendingSinceSequence,
                        baseKey = identity.baseKey, scopeKey = identity.scopeKey }
                    pendingSinceMs[identity.key] = entry
                    pendingSinceCount = pendingSinceCount + 1
                end
                context.waitMs = math.max(0, now - entry.started)
            elseif entry then
                context.waitMs = math.max(0, now - entry.started)
                pendingSinceMs[identity.key] = nil
                pendingSinceCount = math.max(0, pendingSinceCount - 1)
            end
            context.stage = context.stage or context.reason
        end
    end
    return { code = code, context = context }
end
function M.identityFailureCode(identity)
    local codes = {
        prop_object_lookup_failed = "prop_object_lookup_failed",
        prop_object_missing = "prop_object_missing",
        prop_object_replaced = "prop_object_replaced",
        prop_model_changed = "prop_model_changed",
        prop_registry_lookup_failed = "prop_registry_lookup_failed",
        prop_registry_not_local = "prop_registry_not_local",
        prop_registry_wrong_type = "prop_registry_wrong_type",
        prop_registration_locality_invalid = "prop_registration_locality_invalid",
        prop_registration_type_invalid = "prop_registration_type_invalid",
        prop_registration_object_mismatch = "prop_registration_object_mismatch",
        prop_registration_lost = "prop_registration_lost",
        prop_pool_generation_changed = "prop_pool_generation_changed",
        prop_registration_owner_mismatch = "prop_registration_owner_mismatch",
        prop_registration_identity_mismatch = "prop_registration_identity_mismatch",
        prop_pool_entry_mismatch = "prop_pool_entry_mismatch",
    }
    return codes[identity] or "prop_object_identity_invalid"
end
function M.propFailure(record, code, context)
    record.propsFailed = true
    record.propFailure = M.diagnostic(code, context)
    return record.propFailure
end
function M.boundedError(value)
    local message = tostring(value or "unknown")
    message = message:gsub("[%c]", " ")
    return message:sub(1, 160)
end
function M.cleanupError(operation, err)
    if type(log) == "function" then pcall(log, "E", "BeamJoy Avalanche", operation .. " failed: " .. tostring(err)) end
end
function M.update(state, updatePropsImpl)
    local input = type(state) == "table" and state or {}
    local scope = {
        sessionId = input.sessionId,
        round = input.round,
        epoch = input.epoch,
        poolGeneration = input.poolGeneration or input.generation,
    }
    local scopeKey = diagnosticKey(scope.sessionId, scope.round, scope.epoch, scope.poolGeneration)
    if activeDiagnosticScopeKey ~= scopeKey then M.clearPendingSince() end
    activeDiagnosticScopeKey, activeDiagnosticScope = scopeKey, scope
    local ok, result = updatePropsImpl(input)
    if ok ~= false or type(result) ~= "table" or result.code ~= "prop_sync_pending" then
        M.clearPendingSince(scopeKey)
    end
    activeDiagnosticScope = nil
    return ok, result
end

function M.reset()
    activeDiagnosticScopeKey = nil
    M.clearPendingSince()
end

return M
