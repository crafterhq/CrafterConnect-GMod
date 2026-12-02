-- Crafter Connector for Garry's Mod: game adapter, console commands and hooks around the core.
-- Server realm only; nothing here is sent to clients.
local DATA_DIR = "crafter"

local C = include("crafter/core/init.lua")(function(name)
	return include("crafter/core/" .. name .. ".lua")
end)
local env = include("crafter/gmod/platform.lua")(C)
local S = C.settings

-- A Lua refresh re-runs this file: stop the previous instance first
local refreshed = CrafterConnector ~= nil
if refreshed and CrafterConnector.delivery then
	CrafterConnector.delivery:stop()
end

local Connector = { C = C, env = env }
CrafterConnector = Connector

local loadedAt = SysTime()

local function log(color, message)
	MsgC(color, message .. "\n")
end

local game_adapter = {
	game = "gmod",
	platform = "gmod",
	pluginVersion = C.VERSION,
	dataDirectory = DATA_DIR,
}

function game_adapter.logInfo(message)
	log(Color(120, 200, 255), message)
end

function game_adapter.logWarning(message)
	log(Color(255, 190, 60), message)
end

function game_adapter.logError(message)
	log(Color(255, 90, 90), message)
end

--- Human players with a SteamID64 (bots and players already leaving are skipped).
function game_adapter.onlinePlayers()
	local list = {}
	for _, ply in ipairs(player.GetHumans()) do
		if IsValid(ply) and not ply.CrafterLeaving then
			local steamId = ply:SteamID64()
			if C.template.isValidSteamId64(steamId) then
				list[#list + 1] = { steamId64 = steamId, name = ply:Nick(), userId = tostring(ply:UserID()) }
			end
		end
	end
	return list
end

--- Runs a delivery on the server console (main thread). game.ConsoleCommand queues it for the next frame like a
--- line typed on the console; it reports no result, so only a Lua error counts as a failed command.
function game_adapter.execute(command)
	game.ConsoleCommand(command .. "\n")
end

local function hostAndPort()
	local address = game.GetIPAddress and game.GetIPAddress() or ""
	local host, port = address:match("^(.+):(%d+)$")
	return host, tonumber(port) or (GetConVar("hostport") and GetConVar("hostport"):GetInt()) or 27015
end

function game_adapter.serverInfo()
	local host, port = hostAndPort()
	return {
		name = GetHostName(),
		host = host,
		port = port,
		gameVersion = tostring(VERSIONSTR or VERSION or ""),
		maxPlayers = game.MaxPlayers(),
	}
end

function game_adapter.serverStatus()
	local interval = engine.TickInterval()
	return {
		online = #game_adapter.onlinePlayers(),
		maxPlayers = game.MaxPlayers(),
		gameVersion = tostring(VERSIONSTR or VERSION or ""),
		map = game.GetMap(),
		-- Lua restarts on every map change: uptime of the current map
		uptimeSeconds = math.floor(SysTime() - loadedAt),
		tps = interval > 0 and (1 / interval) or nil,
	}
end

--- console.exec (opt-in with "console": true). The Source console gives Lua no output to capture, so the panel gets
--- an empty output list; the command itself runs like a line typed on the server console.
function game_adapter.runConsole(command)
	game.ConsoleCommand(command .. "\n")
	return {}
end

-- Settings and state ---------------------------------------------------------------------------------------------

local settings = S.defaults()
local state = {}

local function warn(message)
	game_adapter.logWarning(message)
end

local function reloadSettings()
	local config = S.loadConfig(env.fs, DATA_DIR, warn)
	state = S.loadState(env.fs, DATA_DIR, warn)
	config.serverToken = S.resolveToken(config.serverToken, state.serverToken)
	settings = config
	if settings.keepAwake then
		-- An empty server hibernates and stops Think, timers, HTTP callbacks and GWSockets callbacks; deliveries and
		-- the 25 s ping need them
		RunConsoleCommand("sv_hibernate_think", "1")
	end
end

function game_adapter.saveToken(token, serverId)
	state = { serverId = serverId, serverToken = token }
	S.saveState(env.fs, DATA_DIR, state)
	-- A token pasted in config.json would win over the new one: clear it (the old token no longer works anyway)
	local config = S.loadConfig(env.fs, DATA_DIR, warn)
	if config.serverToken ~= "" then
		config.serverToken = ""
		S.saveConfig(env.fs, DATA_DIR, config)
		game_adapter.logInfo("[Crafter] Removed the old serverToken from data/crafter/config.json.")
	end
	settings.serverToken = token
end

reloadSettings()

local delivery = C.Delivery.new(env, game_adapter, function()
	return settings
end)
Connector.delivery = delivery

-- Console commands (server console or RCON only) ------------------------------------------------------------------

local M = include("crafter/gmod/messages.lua")
Connector.messages = M

local function say(key, ...)
	return M.text(S.language(settings), key, ...)
end

local function consoleOnly(ply)
	if IsValid(ply) then
		ply:PrintMessage(HUD_PRINTCONSOLE, say("console_only") .. "\n")
		return false
	end
	return true
end

--- Links the server with a code. reply(text, isError) gets the result lines; the code itself is never logged.
local function linkServer(code, reply)
	if not code or code == "" then
		reply(say("connect_usage"), true)
		return
	end
	reply(say("connect_started"))
	delivery:connect(code, function(err, result)
		if err then
			reply(M.connectError(S.language(settings), err), true)
			return
		end
		reply(say("connect_done", result and result.storeName or "?"))
	end)
end

local function consoleReply(text, isError)
	if isError then
		game_adapter.logError(text)
	else
		game_adapter.logInfo(text)
	end
end

local function connectCommand(ply, _, args)
	if not consoleOnly(ply) then
		return
	end
	linkServer(args[1], consoleReply)
end

-- crafter_connect is what the panel's connect dialog shows; crafter_link is the same command
concommand.Add("crafter_connect", connectCommand, nil, "Link this server to a Crafter store: crafter_connect <CODE>")
concommand.Add("crafter_link", connectCommand, nil, "Same as crafter_connect: crafter_link <CODE>")

concommand.Add("crafter_status", function(ply)
	if not consoleOnly(ply) then
		return
	end
	local linked = settings.serverToken ~= nil and settings.serverToken ~= ""
	local lines = {
		say("status_title", C.VERSION),
		linked and say("status_linked_yes", S.tokenPrefix(settings.serverToken)) or say("status_linked_no"),
		say("status_transport", delivery:transportStatus()),
		env.webSocketModule and say("status_ws_loaded") or say("status_ws_missing"),
		say("status_api", S.normalizedApiUrl(settings)),
		say("status_options", tostring(settings.onlineOnly), tostring(settings.console == true), S.language(settings)),
		say("status_queue", delivery:outboxCount(), delivery:heldCount()),
	}
	for _, line in ipairs(lines) do
		game_adapter.logInfo(line)
	end
end, nil, "Show the Crafter connector status")

concommand.Add("crafter_reload", function(ply)
	if not consoleOnly(ply) then
		return
	end
	reloadSettings()
	game_adapter.logInfo(say("reloaded"))
	delivery:start()
end, nil, "Re-read data/crafter/config.json and restart delivery")

-- Chat: !crafter / !crafter link -----------------------------------------------------------------------------------

local function tell(ply, text)
	if IsValid(ply) then
		ply:ChatPrint(text)
	end
end

hook.Add("PlayerSay", "Crafter.Connector.Chat", function(ply, text)
	local parsed = M.parseChat(text)
	if not parsed then
		return
	end
	if parsed.action == "link" and parsed.code then
		-- A superadmin may link the server from chat. The line is swallowed so the code is not shown to everyone.
		if not ply:IsSuperAdmin() then
			tell(ply, say("chat_not_allowed"))
			return ""
		end
		game_adapter.logInfo("[Crafter] " .. ply:Nick() .. " is linking the server from chat.")
		tell(ply, say("chat_link_admin"))
		delivery:connect(parsed.code, function(err, result)
			if err then
				consoleReply(M.connectError(S.language(settings), err), true)
				tell(ply, say("chat_link_admin_failed"))
				return
			end
			tell(ply, say("chat_link_admin_done", result and result.storeName or "?"))
		end)
		return ""
	end
	if parsed.action == "link" then
		-- Steam games have no in-game code: the store takes the SteamID64 from Steam sign-in (game-connectors.md 3)
		local store = type(settings.storeUrl) == "string" and settings.storeUrl:match("^%s*(https?://%S+)%s*$")
		tell(ply, store and say("chat_link_store", store) or say("chat_link_nostore"))
		return ""
	end
	tell(ply, say("chat_help"))
	return ""
end)

-- Hooks ------------------------------------------------------------------------------------------------------------

local function playerOf(ply)
	if not IsValid(ply) or ply:IsBot() then
		return nil
	end
	local steamId = ply:SteamID64()
	if not C.template.isValidSteamId64(steamId) then
		return nil
	end
	return { steamId64 = steamId, name = ply:Nick(), userId = tostring(ply:UserID()) }
end

hook.Add("PlayerInitialSpawn", "Crafter.Connector", function(ply)
	local p = playerOf(ply)
	if p then
		env.guard(function()
			delivery:notifyPlayerJoined(p)
		end)
	end
end)

hook.Add("PlayerDisconnected", "Crafter.Connector", function(ply)
	local p = playerOf(ply)
	if IsValid(ply) then
		ply.CrafterLeaving = true
	end
	if p then
		env.guard(function()
			delivery:notifyPlayerLeft(p)
		end)
	end
end)

hook.Add("ShutDown", "Crafter.Connector", function()
	delivery:stop()
end)

-- Start once the map is loaded (HTTP is not available before)
local started = false
local function start()
	if started then
		return
	end
	started = true
	game_adapter.logInfo(
		"[Crafter] Connector "
			.. C.VERSION
			.. " loaded (data folder garrysmod/data/"
			.. DATA_DIR
			.. ", WebSocket: "
			.. (env.webSocketModule or "GWSockets not installed, HTTP long-poll")
			.. ")."
	)
	delivery:start()
end

local function startSoon()
	timer.Simple(1, function()
		env.guard(start)
	end)
end

hook.Add("InitPostEntity", "Crafter.Connector.Start", startSoon)
if refreshed then
	-- Lua refresh on a running server: InitPostEntity does not fire again
	startSoon()
end
