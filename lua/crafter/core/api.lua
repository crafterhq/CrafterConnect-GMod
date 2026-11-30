-- HTTP client for the plugin endpoints (backend game-connectors.md section 4). Never logs or exposes the token or
-- request headers.
--
-- env.http(request, onResponse(status, body), onFailure(message)); request = { method, url, headers, body,
-- timeoutMs }. Errors passed to callbacks: { kind = "revoked" | "rate_limited" | "http" | "network" |
-- "connect_failed", status?, type?, message? }.
return function(C)
	local Api = {}
	Api.__index = Api

	local S -- C.settings, set on first use (load order)

	--- Uri.EscapeDataString: unreserved characters stay, everything else is %XX.
	function Api.escape(s)
		return (s:gsub("[^%w%-%._~]", function(c)
			return string.format("%%%02X", c:byte())
		end))
	end

	function Api.new(env, getSettings, userAgent)
		S = C.settings
		local self = setmetatable({}, Api)
		self.env = env
		self.getSettings = getSettings
		self.userAgent = userAgent
		self.lastNextPollMs = 0
		return self
	end

	function Api:url(path)
		return S.normalizedApiUrl(self.getSettings()) .. path
	end

	function Api:send(method, path, body, authorized, callback)
		local headers = { ["User-Agent"] = self.userAgent, Accept = "application/json" }
		if authorized then
			headers.Authorization = "Bearer " .. (self.getSettings().serverToken or "")
		end
		local text
		if body ~= nil then
			text = C.json.encode(body)
			headers["Content-Type"] = "application/json"
		end
		local done = false
		self.env.http({
			method = method,
			url = self:url(path),
			headers = headers,
			body = text,
			-- Long polls hold the request up to 25 s
			timeoutMs = 45000,
		}, function(status, responseBody)
			if done then
				return
			end
			done = true
			callback(nil, tonumber(status) or 0, responseBody or "")
		end, function(message)
			if done then
				return
			end
			done = true
			callback({ kind = "network", message = tostring(message or "request failed") })
		end)
	end

	local function statusError(status)
		if status == 401 then
			return { kind = "revoked", status = status }
		elseif status == 429 then
			return { kind = "rate_limited", status = status }
		elseif status < 200 or status > 299 then
			return { kind = "http", status = status, message = "Crafter API returned HTTP " .. status }
		end
		return nil
	end

	--- POST /plugin/v2/connect with a link code. callback(err, { serverId, serverToken, storeName }).
	function Api:connect(code, game, platform, pluginVersion, server, callback)
		local settings = self.getSettings()
		local body = C.json.object({
			code = code,
			game = game,
			platform = platform,
			pluginVersion = pluginVersion,
			protocol = 3,
			transport = (S.useWebSocket(settings) and self.webSocketAvailable ~= false) and "ws" or "http_poll",
			server = C.json.object({
				name = server.name,
				host = server.host,
				port = server.port or 0,
				gameVersion = server.gameVersion,
				maxPlayers = server.maxPlayers or 0,
			}),
		})
		self:send("POST", "/plugin/v2/connect", body, false, function(err, status, text)
			if err then
				return callback(err)
			end
			local parsed = C.codec.decode(text)
			if status < 200 or status > 299 then
				local kind = type(parsed) == "table" and type(parsed.type) == "string" and parsed.type
					or ("http_" .. status)
				return callback({ kind = "connect_failed", type = kind, status = status })
			end
			if
				type(parsed) ~= "table"
				or type(parsed.serverToken) ~= "string"
				or type(parsed.serverId) ~= "string"
			then
				return callback({ kind = "connect_failed", type = "invalid_response", status = status })
			end
			callback(nil, {
				serverId = parsed.serverId,
				serverToken = parsed.serverToken,
				storeName = type(parsed.store) == "table" and type(parsed.store.name) == "string" and parsed.store.name
					or nil,
			})
		end)
	end

	--- GET /plugin/v2/commands as a long poll. players nil = every pending command; an empty list = nobody online.
	--- callback(err, commands)
	function Api:poll(players, waitSeconds, callback)
		local wait = math.max(0, math.min(25, math.floor(waitSeconds or 25)))
		local query = "/plugin/v2/commands?limit=50&wait=" .. wait
		if players then
			local ids = {}
			for i = 1, math.min(#players, 200) do
				ids[i] = players[i]
			end
			query = query .. "&players=" .. Api.escape(table.concat(ids, ","))
		end
		self:send("GET", query, nil, true, function(err, status, text)
			if err then
				return callback(err)
			end
			local failure = statusError(status)
			if failure then
				return callback(failure)
			end
			local parsed = C.codec.decode(text)
			local next = type(parsed) == "table" and tonumber(parsed.nextPollMs) or 0
			self.lastNextPollMs = math.max(0, math.min(next or 0, 60000))
			local commands = {}
			if type(parsed) == "table" and type(parsed.commands) == "table" then
				for _, command in ipairs(parsed.commands) do
					if type(command) == "table" then
						commands[#commands + 1] = command
					end
				end
			end
			callback(nil, commands)
		end)
	end

	--- POST /plugin/v2/acks. acks: { {commandId, status} }, nacks: { {commandId, reason} }.
	function Api:sendAcks(acks, nacks, callback)
		if #acks == 0 and #nacks == 0 then
			return callback(nil)
		end
		local body = C.json.object({ acks = C.json.array(acks), nacks = C.json.array(nacks) })
		self:send("POST", "/plugin/v2/acks", body, true, function(err, status)
			callback(err or statusError(status))
		end)
	end

	--- POST /plugin/v2/events (hello, heartbeat, player_join, player_left). events: { {event, data} }.
	function Api:sendEvents(events, callback)
		if #events == 0 then
			return callback(nil)
		end
		local list = C.json.array({})
		for i, e in ipairs(events) do
			list[i] = C.json.object({ event = e.event, data = C.json.object(e.data or {}) })
		end
		self:send("POST", "/plugin/v2/events", C.json.object({ events = list }), true, function(err, status)
			callback(err or statusError(status))
		end)
	end

	C.Api = Api
end
