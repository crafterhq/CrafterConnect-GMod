-- Connector-side variables (backend game-connectors.md section 5): {player_id}, {steamid64}, {steamid},
-- {username}, {player_name}, {userid}. One pass, unknown tokens are left as they are, unsafe values are rejected.
-- Same rules as CommandTemplate in shared/Crafter.Connectors.Core.
return function(C)
	local T = {}

	--- Value of a variable this game (or this command) cannot fill: rendering it is unknown_variable.
	T.NONE = setmetatable({}, {
		__tostring = function()
			return "<none>"
		end,
	})

	--- Variables that need the player to be online on this server.
	T.ONLINE_VARIABLES = { "player_name", "userid" }

	local TOKEN = "{([a-z0-9_]+)}"

	function T.isValidSteamId64(value)
		return type(value) == "string" and #value == 17 and value:match("^7656119%d+$") ~= nil
	end

	-- SteamID64 = 76561197960265728 + account id. The number does not fit a Lua double exactly, but the prefix
	-- 7656119 is fixed for valid ids, so only the last 10 digits are needed.
	local ACCOUNT_BASE = 7960265728

	--- Legacy SteamID text (STEAM_0:Y:Z, what ply:SteamID() returns and ULX / ServerGuard ids use) of a SteamID64.
	function T.legacySteamId(steamId64)
		if not T.isValidSteamId64(steamId64) then
			return nil
		end
		local account = tonumber(steamId64:sub(8)) - ACCOUNT_BASE
		if account < 0 or account > 4294967295 then
			return nil
		end
		return "STEAM_0:" .. (account % 2) .. ":" .. math.floor(account / 2)
	end

	--- Whether the template uses any of the given variable names.
	function T.uses(template, names)
		if type(template) ~= "string" then
			return false
		end
		for name in template:gmatch(TOKEN) do
			for _, wanted in ipairs(names) do
				if name == wanted then
					return true
				end
			end
		end
		return false
	end

	-- Control characters as .NET char.IsControl sees them (U+0000-U+001F, U+007F-U+009F) plus the Unicode line
	-- separators U+2028 / U+2029. Works on the UTF-8 bytes.
	local function controlAt(s, i)
		local b = s:byte(i)
		if b < 32 or b == 127 then
			return true
		end
		if b == 0xC2 then
			local b2 = s:byte(i + 1)
			return b2 ~= nil and b2 >= 0x80 and b2 <= 0x9F
		end
		if b == 0xE2 then
			local b2, b3 = s:byte(i + 1, i + 2)
			return b2 == 0x80 and (b3 == 0xA8 or b3 == 0xA9)
		end
		return false
	end

	--- A value may not change the command's structure: no " ' ; \ and no line breaks or control characters.
	function T.isSafeValue(value)
		if type(value) ~= "string" then
			return false
		end
		for i = 1, #value do
			local b = value:byte(i)
			if b == 34 or b == 39 or b == 59 or b == 92 or controlAt(value, i) then
				return false
			end
		end
		return true
	end

	local function charCount(s)
		local _, continuation = s:gsub("[\128-\191]", "")
		return #s - continuation
	end

	--- Input rule for console.exec (section 9.9): one line, no control characters, at most 512 characters.
	function T.isSafeConsoleInput(command)
		if type(command) ~= "string" or not command:find("%S") or charCount(command) > 512 then
			return false
		end
		for i = 1, #command do
			if controlAt(command, i) then
				return false
			end
		end
		return true
	end

	--- Fills the variables. Returns the command, or nil plus a nack reason.
	function T.render(template, values)
		if type(template) ~= "string" then
			return nil, "command_failed"
		end
		local out = {}
		local last = 1
		local pos = 1
		while true do
			local s, e, name = template:find(TOKEN, pos)
			if not s then
				break
			end
			local value = values[name]
			if value ~= nil then
				if value == T.NONE then
					return nil, "unknown_variable"
				end
				if value == "" or not T.isSafeValue(value) then
					return nil, "unsafe_variable"
				end
				out[#out + 1] = template:sub(last, s - 1)
				out[#out + 1] = value
				last = e + 1
			end
			pos = e + 1
		end
		out[#out + 1] = template:sub(last)
		return table.concat(out)
	end

	local function str(value)
		if type(value) == "string" then
			return value
		end
		return nil
	end

	--- The identity a command targets: identity.value, else player.
	function T.commandIdentity(command)
		local identity = type(command.identity) == "table" and command.identity or nil
		return (identity and str(identity.value)) or str(command.player)
	end

	--- The value set for one command (section 5 table). online: { steamId64, name, userId } or nil.
	function T.values(command, online)
		local id = T.commandIdentity(command)
		local identity = type(command.identity) == "table" and command.identity or nil
		local isSteam = identity ~= nil and identity.type == "steam64"
		local player = str(command.player)
		return {
			player_id = id or T.NONE,
			steamid64 = (isSteam and id) or T.NONE,
			steamid = (isSteam and T.legacySteamId(id)) or T.NONE,
			username = (online and online.name) or player or T.NONE,
			player_name = (online and online.name) or T.NONE,
			userid = (online and online.userId) or T.NONE,
		}
	end

	C.template = T
end
