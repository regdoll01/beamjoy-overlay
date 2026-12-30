--[[
BeamJoyAbstract for BeamMP
Copyright (C) 2025 TontonSamael

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program. If not, see <https://www.gnu.org/licenses/>.

Contact : https://github.com/my-name-is-samael
]]

-- BeamMP's plugin hot reload runs this file again, then onInit, when it changes on disk (an update
-- swapping it in does) : that would load everything a second time over the running server. The
-- running one is kept as it is ; the new files wait for a restart
if BJSRunning then
    return
end

require("utils/log")
require("utils/lua")
require("utils/string")
require("utils/table")
require("utils/math")
require("utils/mp")
require("utils/FS")

BJSPluginPath = debug.getinfo(1).source:gsub("\\", "/")
BJSPluginPath = BJSPluginPath:sub(1, (BJSPluginPath:find("BeamJoyServer.lua")) - 2)

local M = {
    BUILD = -1,
    VERSION = "INVALID",
    dependencies = { "utils_async", "utils_sha", "utils_json", "utils_toml",
        "dao_main", "dao_core", "dao_config", "dao_whitelist", "dao_groups", "dao_players",
        "dao_permissions", "dao_groups", "dao_environment", "dao_activity", "dao_bundled",
        "dao_maps", "dao_vehiclePresets", "dao_vehicleBuilds", "dao_vehicleBuildPhotos", "dao_footballGoals", "dao_escortLeaderboard", "dao_avalancheLeaderboard",
        "services_core", "services_lang", "services_config", "services_groups",
        "services_players", "services_vehicles", "services_chat", "services_cache",
        "services_permissions", "services_ghostTraffic", "services_ghostTrafficPool", "services_traffic", "services_consoleCommands",
        "services_activityConfig", "services_chatCommands", "services_environment",
        "services_broadcast", "services_maps", "services_mapVote", "services_kickVote",
        "services_clockSync", "services_vehiclePresets", "services_props", "services_races", "services_racePhases", "services_raceGrid", "services_raceFreeroam",
        "services_hunter", "services_hunterGrid",
        "services_infected", "services_infectedGrid",
        "services_derby", "services_derbyGrid", "services_escort", "services_escortGrid",
        "services_football", "services_avalancheCatalog", "services_avalancheCrew",
        "services_avalanchePropPool", "services_avalancheGrid", "services_avalanche",
        "services_footballGoals",
        "services_escortLeaderboard",
        "services_avalancheLeaderboard",
        "services_footballGrid",
        "services_freeroamChallenges",
        "services_freeroamData",
        "services_busLines", "services_busRuns", "services_dragStrips", "services_driftZones",
        "services_deliveryPoints", "services_deliveries", "services_lobbyInvites", "services_crews",
        "services_vehicleInteractions", "services_playerPursuit",
        "services_identity", "services_discord", "services_jobs", "services_updater", "services_plugins", "services_api", "services_pluginOverlay", "services_pluginUi",
        "services_pluginPages",
        "communications_rx", "communications_tx" },
}

local function loadVersion()
    local file = io.open(BJSPluginPath .. "/buildversion", "r")
    if file then
        M.BUILD = file:read("*number")
        file:close()
    else
        LogError("buildversion file not found")
    end

    file = io.open(BJSPluginPath .. "/version", "r")
    if file then
        M.VERSION = file:read("*a"):gsub("\n", ""):gsub(" ", "")
        file:close()
    else
        LogError("version file not found")
    end

    file = io.open(BJSPluginPath .. "/overlaybuild", "rb")
    if file then
        local value = file:read("*a")
        file:close()
        M.OVERLAY_BUILD = value and #value == 65 and value:sub(65) == "\n" and
            value:sub(1, 64):match("^[0-9a-f]+$") and value:sub(1, 64) or nil
    end
    if not M.OVERLAY_BUILD then
        LogWarn("BeamJoyServer overlay build marker missing or invalid; overlay unknown")
    end
    file = io.open(BJSPluginPath .. "/overlayversion", "rb")
    if file then
        local value = file:read("*a")
        file:close()
        M.OVERLAY_VERSION = value and value:match("^([0-9]+%.[0-9]+%.[0-9]+)\n$") or nil
    end
end
loadVersion()

local function drawArt()
    -- https://patorjk.com/software/taag/#p=display&h=3&v=3&f=Slant&t=BeamJoy%20Sandbox
    LogDebug([[

    ____                           __               _____                 ____
   / __ )___  ____  ____ ___      / /___  __  __   / ___/____  ____  ____/ / /_  ____  _  __
  / __  / _ \/ __ `/ __ `__ \__  / / __ \/ / / /   \__ \/ __ `/ __ \/ __  / __ \/ __ \| |/_/
 / /_/ /  __/ /_/ / / / / / / /_/ / /_/ / /_/ /   ___/ / /_/ / / / / /_/ / /_/ / /_/ _>  <
/_____/\___/\__,_/_/ /_/ /_/\____/\____/\__, /   /____/\__,_/_/ /_/\__,_/_.___/\____/_/|_|
                                       /____/
]])
end

local function checkWritePermissions()
    local target = BJSPluginPath .. "/tmp"
    if not FS.Exists(target) then
        FS.CreateDirectory(target)
        if not FS.Exists(target) then
            return false
        end
        FS.RemoveDirectory(target)
    else
        FS.RemoveDirectory(target)
        if FS.Exists(target) then
            return false
        end
    end

    return true
end

local function loadExtensions()
    _G.extensions = _G.extensions or {}
    local reserved = { "hook", "hookWithReturn" }
    local function _load(deps)
        for _, rawDep in pairs(deps) do
            local dep = Table(rawDep:split2("_")):join("/")
            if table.includes(reserved, dep) then
                LogError(string.format("Extension \"%s\" cannot be loaded (reserved keyword)", dep))
            elseif not _G[rawDep] then
                _G[rawDep] = require(dep)
                extensions[rawDep] = _G[rawDep]
                if type(extensions[rawDep].dependencies) == "table" then
                    _load(extensions[rawDep].dependencies)
                end
            end
        end
    end
    _load(M.dependencies)
    ---@param key string
    extensions.hook = function(key, ...)
        for extName, ext in pairs(_G.extensions) do
            if type(ext) == "table" and type(ext[key]) == "function" then
                local ok, res = pcall(ext[key], ...)
                if not ok then
                    LogError(string.format("Error firing event %s.%s : %s", extName, key, res))
                end
            end
        end
    end
    ---@param key string
    ---@return any
    extensions.hookWithReturn = function(key, ...)
        for extName, ext in pairs(_G.extensions) do
            if type(ext) == "table" and type(ext[key]) == "function" then
                local ok, res = pcall(ext[key], ...)
                if not ok then
                    LogError(string.format("Error firing event %s.%s : %s", extName, key, res))
                elseif res ~= nil then
                    return res
                end
            end
        end
    end
    extensions.hook("onPreInit")
    extensions.hook("onInit")
end

--- BeamJoyServerHooks is a separate plugin folder (Resources/Server/BeamJoyServerHooks) that
--- relays chat and console input to BeamJoy (see its own header for why). Real, reported case : a
--- fresh install without that folder started with no error at all, but every `bj` console command
--- answered "Unknown command" and chat never reached BeamJoy. Nothing inside this plugin can tell
--- the events aren't coming, so check for the folder and say so loudly at startup instead.
local function checkHooksPlugin()
    local hooksFile = BJSPluginPath:gsub("BeamJoyServer$", "BeamJoyServerHooks") .. "/BeamJoyServerHooks.lua"
    if not FS.Exists(hooksFile) then
        LogError("BeamJoyServerHooks plugin not found (expected " .. hooksFile .. "). Chat, chat " ..
            "commands and `bj` console commands won't work until the BeamJoyServerHooks folder from " ..
            "the release zip is copied next to BeamJoyServer in Resources/Server, then the server restarted.")
    end
end

local function loadHooks()
    for hook, data in pairs({
        BJSUpdate = { handler = "onUpdate", timer = 100 },
        BJSSlowUpdate = { handler = "onSlowUpdate", timer = 1000 },
        onBJSChatMessage = { handler = "onChatMessage" },
        onBJSConsoleInput = { handler = "onConsoleInput" },
        onPlayerAuth = { handler = "onPlayerAuth", withReturn = true },
        onPlayerConnecting = { handler = "onPlayerConnecting" },
        onPlayerJoining = { handler = "onPlayerJoining" },
        onPlayerJoin = { handler = "onPlayerJoin" },
        onPlayerDisconnect = { handler = "onPlayerDisconnect" },
        onVehicleSpawn = { handler = "onVehicleSpawn", withReturn = true },
        onVehicleReset = { handler = "onVehicleReset" },
        onVehicleEdited = { handler = "onVehicleEdited", withReturn = true },
        onVehiclePaintChanged = { handler = "onVehiclePaintChanged" },
        onVehicleDeleted = { handler = "onVehicleDeleted" },
    }) do
        _G[data.handler] = function(...)
            if data.withReturn then
                -- The first auth hook may return early (staff bypass). Capture the current
                -- BeamMP identity before dispatch so Football's all-time goals are never keyed
                -- by an older name-based player record or a reused connection id.
                if data.handler == "onPlayerAuth" and services_footballGoals then
                    services_footballGoals.captureAuth(...)
                end
                if data.handler == "onPlayerAuth" and services_escortLeaderboard then
                    services_escortLeaderboard.captureAuth(...)
                end
                if data.handler == "onPlayerAuth" and services_avalancheLeaderboard then
                    services_avalancheLeaderboard.captureAuth(...)
                end
                return extensions.hookWithReturn(data.handler, ...)
            else
                -- Preserve an authenticated Football match identity before its disconnect hook
                -- clears the per-connection auth mapping (the hook iteration order is unspecified).
                if data.handler == "onPlayerDisconnect" and services_footballGoals and
                    services_footballGoals.captureDisconnect then
                    services_footballGoals.captureDisconnect(...)
                end
                if data.handler == "onPlayerDisconnect" and services_escortLeaderboard and
                    services_escortLeaderboard.captureDisconnect then
                    services_escortLeaderboard.captureDisconnect(...)
                end
                if data.handler == "onPlayerDisconnect" and services_avalancheLeaderboard and
                    services_avalancheLeaderboard.captureDisconnect then
                    services_avalancheLeaderboard.captureDisconnect(...)
                end
                extensions.hook(data.handler, ...)
            end
        end
        MP.RegisterEvent(hook, data.handler)
        if data.timer then
            MP.CreateEventTimer(hook, data.timer)
        end
    end
end

function _G.onInit() ---@diagnostic disable-line
    if BJSRunning then
        LogInfo("BeamJoyServer files changed on disk : restart the server to run them")
        return
    end
    LogInfo(string.format("Loading BeamJoyServer (v%s, build %d, overlay %s)", M.VERSION, M.BUILD,
        (M.OVERLAY_VERSION and "v" .. M.OVERLAY_VERSION .. " " or "") .. (M.OVERLAY_BUILD and M.OVERLAY_BUILD:sub(1, 12) or "unknown")))
    drawArt()
    if not CheckServerVersion(3, 9) then
        LogError("BeamJoySandbox requires BeamMP Server v3.9.0+")
        return
    end
    if not checkWritePermissions() then
        LogError("BeamJoy requires write permissions, please fix before restarting the server")
        return
    end
    loadExtensions()
    loadHooks()
    BJSRunning = true
    checkHooksPlugin()
    LogInfo(string.format("BeamJoyServer loaded (v%s, build %d, overlay %s)", M.VERSION, M.BUILD,
        (M.OVERLAY_VERSION and "v" .. M.OVERLAY_VERSION .. " " or "") .. (M.OVERLAY_BUILD and M.OVERLAY_BUILD:sub(1, 12) or "unknown")))
end

BeamJoyServer = M
