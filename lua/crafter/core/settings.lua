-- Connector settings shared by every game (backend game-connectors.md section 6) and the connector's files in its data
-- folder: config.json (edited by the admin) and state.json (server id + token written by crafter_connect, never
-- logged). Same behaviour as ConnectorSettings / ConnectorFiles in the C# and Java cores.
return function(C)
	local S = {}

	S.DEFAULT_API_URL = "https://api.crafter.net.tr"
	S.CONFIG_FILE = "config.json"
	S.STATE_FILE = "state.json"
	S.TRANSPORT_AUTO = "auto"
	S.TRANSPORT_HTTP = "http"

	-- Keys a game adds to config.json on top of the shared ones (see S.addKeys)
	local EXTRA_DEFAULTS = {}

	local function copyValue(value)
		if type(value) ~= "table" then
			return value
		end
		local copy = {}
		for k, v in pairs(value) do
			copy[k] = copyValue(v)
		end
		return copy
	end

	function S.defaults()
		local defaults = S.baseDefaults()
		for key, value in pairs(EXTRA_DEFAULTS) do
			defaults[key] = copyValue(value)
		end
		return defaults
	end

	function S.baseDefaults()
		return {
			apiUrl = S.DEFAULT_API_URL,
			serverToken = "",
			pollIntervalSeconds = 10,
			onlineOnly = true,
			commandDelayMs = 250,
			debug = false,
			-- auto: WebSocket protocol 3 (GWSockets) with HTTP long-poll fallback; http: HTTP long-poll only
			transport = S.TRANSPORT_AUTO,
			-- console capability (panel console.exec): off unless the admin turns it on
			console = false,
			-- sv_hibernate_think 1, so an empty server keeps its timers, HTTP and WebSocket running
			keepAwake = true,
			-- Language of command replies and player chat messages: en or tr (logs stay English)
			language = "en",
			-- Store website shown by !crafter link (players link Steam there), e.g. https://store.example.com
			storeUrl = "",
		}
	end

	local function trim(s)
		return (s:gsub("^%s+", ""):gsub("%s+$", ""))
	end

	--- apiUrl without trailing slashes; empty = the default.
	function S.normalizedApiUrl(settings)
		local api = type(settings.apiUrl) == "string" and trim(settings.apiUrl) or ""
		if api == "" then
			return S.DEFAULT_API_URL
		end
		return (api:gsub("/+$", ""))
	end

	--- apiUrl with https -> wss (http -> ws) plus the protocol 3 path (section 9.1).
	function S.webSocketUrl(settings)
		local api = S.normalizedApiUrl(settings)
		local lower = api:lower()
		if lower:sub(1, 8) == "https://" then
			api = "wss://" .. api:sub(9)
		elseif lower:sub(1, 7) == "http://" then
			api = "ws://" .. api:sub(8)
		end
		return api .. "/website/plugin/wss?protocol=3"
	end

	function S.useWebSocket(settings)
		local transport = type(settings.transport) == "string" and trim(settings.transport):lower() or ""
		return transport ~= S.TRANSPORT_HTTP
	end

	function S.effectivePollSeconds(settings)
		local poll = tonumber(settings.pollIntervalSeconds) or 10
		return poll < 5 and 5 or poll
	end

	function S.effectiveCommandDelayMs(settings)
		local delay = tonumber(settings.commandDelayMs) or 0
		return delay < 0 and 0 or delay
	end

	--- Message language: "tr" or "en" (anything else).
	function S.language(settings)
		local language = type(settings.language) == "string" and trim(settings.language):lower() or ""
		return language == "tr" and "tr" or "en"
	end

	--- A token pasted in the config wins over the one saved by the connect command.
	function S.resolveToken(configured, saved)
		if type(configured) == "string" and configured:find("%S") then
			return trim(configured)
		end
		return type(saved) == "string" and saved or ""
	end

	--- First 8 characters of the token, the only part that may be logged.
	function S.tokenPrefix(token)
		if type(token) ~= "string" or token == "" then
			return "(none)"
		end
		return token:sub(1, 8) .. "…"
	end

	--- HTTP retry delay after a failed cycle: 5 s, doubling, at most 5 min (section 4.5). Milliseconds.
	function S.nextBackoff(currentMs)
		if not currentMs or currentMs <= 0 then
			return 5000
		end
		return math.min(currentMs * 2, 300000)
	end

	-- Files ----------------------------------------------------------------------------------------------------------

	local KEYS
	KEYS = {
		{ "apiUrl", "string" },
		{ "serverToken", "string" },
		{ "pollIntervalSeconds", "number" },
		{ "onlineOnly", "boolean" },
		{ "commandDelayMs", "number" },
		{ "debug", "boolean" },
		{ "transport", "string" },
		{ "console", "boolean" },
		{ "keepAwake", "boolean" },
		{ "language", "string" },
		{ "storeUrl", "string" },
	}

	--- Game specific config keys: entries { name, type, default } with type "string", "number", "boolean" or
	--- "table" (a JSON array or object). Call before the first loadConfig; loadConfig keeps and saveConfig writes them.
	function S.addKeys(entries)
		for _, entry in ipairs(entries) do
			local present = false
			for _, key in ipairs(KEYS) do
				present = present or key[1] == entry[1]
			end
			if not present then
				KEYS[#KEYS + 1] = { entry[1], entry[2] }
			end
			EXTRA_DEFAULTS[entry[1]] = copyValue(entry[3])
		end
	end

	function S.prettyConfig(settings)
		local lines = {}
		for i, entry in ipairs(KEYS) do
			local key = entry[1]
			local value = settings[key]
			if entry[2] == "number" then
				value = math.floor(tonumber(value) or 0)
			elseif entry[2] == "table" and type(value) == "table" and next(value) == nil then
				value = C.json.array({})
			end
			lines[i] = "  " .. C.json.encode(key) .. ": " .. C.json.encode(value)
		end
		return "{\n" .. table.concat(lines, ",\n") .. "\n}\n"
	end

	--- Reads config.json. A missing file is created with the defaults; a broken file is left alone (the admin may be
	--- editing it) and the defaults are used with a warning.
	function S.loadConfig(fs, directory, warn)
		local defaults = S.defaults()
		local path = directory .. "/" .. S.CONFIG_FILE
		fs.mkdir(directory)
		local text = fs.read(path)
		if not text then
			fs.write(path, S.prettyConfig(defaults))
			return defaults
		end
		local data = C.codec.decode(text)
		if type(data) ~= "table" then
			warn("[Crafter] Could not read " .. S.CONFIG_FILE .. " (invalid JSON); using defaults.")
			return defaults
		end
		local settings = S.defaults()
		for _, entry in ipairs(KEYS) do
			local value = data[entry[1]]
			if type(value) == entry[2] then
				settings[entry[1]] = value
			end
		end
		return settings
	end

	function S.saveConfig(fs, directory, settings)
		fs.mkdir(directory)
		fs.write(directory .. "/" .. S.CONFIG_FILE, S.prettyConfig(settings))
	end

	--- Reads state.json; missing or broken = not linked. Returns { serverId, serverToken } (fields may be nil).
	function S.loadState(fs, directory, warn)
		local text = fs.read(directory .. "/" .. S.STATE_FILE)
		if not text then
			return {}
		end
		local data = C.codec.decode(text)
		if type(data) ~= "table" then
			warn("[Crafter] Could not read " .. S.STATE_FILE .. "; link the server again.")
			return {}
		end
		return {
			serverId = type(data.serverId) == "string" and data.serverId or nil,
			serverToken = type(data.serverToken) == "string" and data.serverToken or nil,
		}
	end

	function S.saveState(fs, directory, state)
		fs.mkdir(directory)
		local text = C.json.encode(C.json.object({ serverId = state.serverId, serverToken = state.serverToken }))
		fs.write(directory .. "/" .. S.STATE_FILE, text .. "\n")
	end

	C.settings = S
end
