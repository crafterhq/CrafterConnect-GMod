-- One WebSocket session (backend game-connectors.md section 9): connect with the bearer token, hello -> welcome, then
-- commands, acks, heartbeat, events and requests until the socket closes. Reports how it ended:
-- { welcomed, closeCode, closeReason, uptimeMs, failure }. Port of WebSocketSession in shared/Crafter.Connectors.Core.
return function(C)
	local S, P, E, T = C.settings, C.policy, C.envelope, C.template
	local TYPES, CAPS = E.TYPES, E.CAPABILITIES

	local Session = {}
	Session.__index = Session

	local MAX_INBOUND_BYTES = 256 * 1024
	local MAX_OPEN_REQUESTS = 16
	local MAX_CONSOLE_LINES = 200
	local MAX_CONSOLE_BYTES = 16 * 1024

	local METHOD_CAPABILITIES = {
		["player.online"] = CAPS.playerOnline,
		["players.list"] = CAPS.players,
		["server.status"] = CAPS.serverStatus,
		["console.exec"] = CAPS.console,
	}

	function Session.new(owner, number, onWelcome, onEnd)
		local self = setmetatable({}, Session)
		self.owner = owner
		self.env = owner.env
		self.game = owner.game
		self.options = owner.options
		self.settings = owner.settings()
		self.carrier = "ws" .. number .. ":"
		self.onWelcome = onWelcome
		self.onEnd = onEnd
		self.ids = E.ids()
		self.ackMessages = {}
		self.reported = {}
		self.accepted = {}
		self.interval = self.options.heartbeatIntervalMs
		self.timeout = self.options.heartbeatTimeoutMs
		self.maxMessageBytes = 65536
		self.maxBatch = 100
		self.rate = 20
		self.burst = 60
		self.tokens = 60
		self.tokensAt = self.env.clock()
		self.sendQueue = {}
		self.identityType = "steam64"
		self.openRequests = 0
		self.connected = false
		self.welcomed = false
		self.ended = false
		return self
	end

	function Session:now()
		return self.env.clock()
	end

	function Session:debug(line)
		if self.settings.debug then
			self.game.logInfo("[Crafter] " .. line)
		end
	end

	--- Runs fn after ms while this session is alive.
	function Session:after(ms, fn)
		self.env.timer(math.max(0, ms), function()
			if not self.ended then
				fn()
			end
		end)
	end

	function Session:run()
		local owner = self.owner
		local url = self.options.webSocketUrl or S.webSocketUrl(self.settings)
		-- Game facts first: hello must follow the upgrade within 10 s
		self.info = owner:safeServerInfo()
		local headers = {
			-- The token goes only in this header, never in the URL or a log line
			Authorization = "Bearer " .. (self.settings.serverToken or ""),
			["User-Agent"] = C.Delivery.userAgent(self.game),
		}
		local ok, socket = pcall(self.env.websocket, url, headers, {
			onConnected = function()
				self:onConnected()
			end,
			onMessage = function(text)
				self:onMessage(text)
			end,
			onError = function(message)
				self.lastError = tostring(message or "")
			end,
			onDisconnected = function(reported)
				self:onDisconnected(reported)
			end,
		})
		if not ok or not socket then
			self.socket = nil
			return self:finish({ failure = "connect failed: " .. tostring(socket or "no WebSocket module") })
		end
		self.socket = socket
		self:after(self.options.connectTimeoutMs, function()
			if not self.connected then
				self:abort({ failure = "connect timeout" })
			end
		end)
		local opened, err = pcall(socket.open)
		if not opened then
			self:abort({ failure = "connect failed: " .. tostring(err) })
		end
	end

	--- Ends the session once; the socket is closed if it is still open.
	function Session:finish(outcome)
		if self.ended then
			return
		end
		if self.welcomed then
			outcome.welcomed = true
			outcome.uptimeMs = self:now() - (self.welcomedAt or self:now())
		end
		self.welcomed = false
		self.ended = true
		-- Unconfirmed acks (resume and ack messages) go back to the outbox
		self.owner:returnCarrier(self.carrier)
		self.onEnd(outcome)
	end

	--- Ends the session and drops the socket without waiting for a close frame.
	function Session:abort(outcome)
		local socket = self.socket
		self:finish(outcome)
		if socket then
			pcall(socket.closeNow)
		end
	end

	--- Normal close when the server shuts down or the connector restarts. The owner ignores the outcome.
	function Session:closeForShutdown()
		if self.ended then
			return
		end
		self.ended = true
		self.welcomed = false
		self.owner:returnCarrier(self.carrier)
		if self.socket then
			pcall(self.socket.close)
		end
	end

	function Session:onConnected()
		if self.ended then
			return
		end
		self.connected = true
		self.resume = self.owner:takeOutbox(100, 100, self.carrier .. "resume")
		self:send(self:hello(self.resume))
		self:after(self.options.welcomeTimeoutMs, function()
			if not self.welcomed then
				self:abort({ failure = "no welcome within " .. math.floor(self.options.welcomeTimeoutMs / 1000) .. " s" })
			end
		end)
	end

	function Session:onDisconnected(reported)
		if self.ended then
			return
		end
		-- Before the upgrade completed the module reports a transport error text, never a close reason
		local code = self.connected and P.closeCodeOf(reported) or nil
		-- Without a close code from the module, the error message the backend sent before closing tells which one
		if not code and self.errorCode then
			code = self.errorCode
		end
		local outcome = { closeCode = code, closeReason = type(reported) == "string" and reported or nil }
		if not self.connected then
			outcome.failure = "connect failed: " .. ((self.lastError ~= nil and self.lastError ~= "") and self.lastError or "refused")
		elseif not code then
			outcome.failure = "closed without a close frame"
		end
		self:finish(outcome)
	end

	-- Messages out ----------------------------------------------------------------------------------------------------

	function Session:newMessage(kind, data, re, name)
		return { type = kind, id = self.ids.next(), ts = self.env.unixMs(), re = re, name = name, data = data or {} }
	end

	function Session:hello(resume)
		local caps = C.json.array({})
		for _, cap in ipairs(self.owner:supportedCapabilities()) do
			caps[#caps + 1] = cap
		end
		local acks, nacks = C.json.array({}), C.json.array({})
		for _, entry in ipairs(resume) do
			if entry.isNack then
				nacks[#nacks + 1] = C.json.object({ commandId = entry.commandId, reason = entry.status })
			else
				acks[#acks + 1] = C.json.object({ commandId = entry.commandId, status = entry.status })
			end
		end
		return self:newMessage(TYPES.hello, {
			protocol = C.json.object({ min = 3, max = 3 }),
			game = self.game.game,
			platform = self.game.platform,
			pluginVersion = self.game.pluginVersion,
			gameVersion = self.info.gameVersion,
			maxPlayers = self.info.maxPlayers or 0,
			capabilities = caps,
			onlineOnly = self.settings.onlineOnly == true,
			resume = C.json.object({ acks = acks, nacks = nacks }),
		})
	end

	function Session:applyWelcome(welcome)
		local data = welcome.data
		self.sessionId = type(data.sessionId) == "string" and data.sessionId or nil
		if type(data.identityType) == "string" then
			self.identityType = data.identityType
		end
		if type(data.capabilities) == "table" then
			for _, cap in ipairs(data.capabilities) do
				if type(cap) == "string" then
					self.accepted[cap] = true
				end
			end
		end
		if type(data.heartbeat) == "table" then
			local interval, timeout = tonumber(data.heartbeat.intervalMs), tonumber(data.heartbeat.timeoutMs)
			if interval and interval > 0 then
				self.interval = interval
			end
			if timeout and timeout > 0 then
				self.timeout = timeout
			end
		end
		if type(data.limits) == "table" then
			local limits = data.limits
			self.maxMessageBytes = tonumber(limits.maxMessageBytes) or self.maxMessageBytes
			self.maxBatch = math.max(1, tonumber(limits.maxBatch) or self.maxBatch)
			self.rate = math.max(1, tonumber(limits.ratePerSecond) or self.rate)
			self.burst = math.max(1, tonumber(limits.burst) or self.burst)
			self.tokens = self.burst
		end
	end

	--- Sends one message; false when it could not be sent (session over or message too large).
	function Session:send(message)
		if self.ended or not self.socket then
			return false
		end
		local text = E.serialize(message)
		if #text > self.maxMessageBytes then
			self.game.logWarning(
				"[Crafter] Not sending a "
					.. message.type
					.. " message of "
					.. #text
					.. " bytes (limit "
					.. self.maxMessageBytes
					.. ")."
			)
			return false
		end
		self.sendQueue[#self.sendQueue + 1] = text
		self:drainSendQueue()
		return true
	end

	--- Token bucket from welcome.limits (20/s, burst 60): stay under the backend's inbound limit.
	function Session:drainSendQueue()
		if self.drainScheduled then
			return
		end
		local now = self:now()
		self.tokens = math.min(self.burst, self.tokens + (now - self.tokensAt) / 1000 * self.rate)
		self.tokensAt = now
		while #self.sendQueue > 0 and self.tokens >= 1 do
			self.tokens = self.tokens - 1
			local text = table.remove(self.sendQueue, 1)
			pcall(self.socket.write, text)
		end
		if #self.sendQueue > 0 then
			self.drainScheduled = true
			self:after(math.ceil((1 - self.tokens) / self.rate * 1000), function()
				self.drainScheduled = false
				self:drainSendQueue()
			end)
		end
	end

	-- Messages in -----------------------------------------------------------------------------------------------------

	function Session:touch()
		self.lastInbound = self:now()
	end

	function Session:onMessage(text)
		if self.ended then
			return
		end
		if type(text) ~= "string" then
			return
		end
		if #text > MAX_INBOUND_BYTES then
			return self:abort({ closeCode = P.CLOSE.TOO_BIG, failure = "inbound message above 256 KiB" })
		end
		if not self.welcomed then
			local message = E.parse(text)
			if not message then
				return
			end
			if message.type == TYPES.welcome then
				self:onWelcomeMessage(message)
			elseif message.type == TYPES.error then
				self:logError(message)
			end
			return
		end
		self:touch()
		self:dispatch(text)
	end

	function Session:onWelcomeMessage(welcome)
		self:applyWelcome(welcome)
		self.owner:confirmOutbox(self.resume or {})
		self.welcomedAt = self:now()
		self:touch()
		self.welcomed = true
		self.onWelcome()
		self.game.logInfo("[Crafter] Connected over WebSocket (session " .. (self.sessionId or "?") .. ").")
		self:schedulePing()
		self:scheduleWatchdog()
		if self.accepted[CAPS.players] then
			self:sendSnapshot(self.owner:safeOnlinePlayers())
		end
		self:signalAcks()
		self.owner:releaseHeld()
	end

	function Session:dispatch(text)
		local message = E.parse(text)
		if not message or message.v ~= E.VERSION then
			return self:debug("Ignored a message that is not a protocol 3 envelope.")
		end
		local kind = message.type
		if kind == TYPES.command then
			self:onCommand(message)
		elseif kind == TYPES.ping then
			self:send(self:newMessage(TYPES.pong, nil, message.id))
		elseif kind == TYPES.pong then
			return
		elseif kind == TYPES.response then
			self:onResponse(message)
		elseif kind == TYPES.request then
			self:handleRequest(message)
		elseif kind == TYPES.event then
			-- connectors.config / settings.updated: this connector declares neither capability
			self:debug("Ignored event " .. (message.name or "?") .. ".")
		elseif kind == TYPES.error then
			self:logError(message)
		else
			self:debug("Ignored message type " .. kind .. ".")
		end
	end

	function Session:onCommand(message)
		local command = message.data
		if type(command.commandId) ~= "string" or command.commandId == "" then
			return self:debug("Ignored a command without commandId.")
		end
		self.owner:enqueuePush(command)
	end

	function Session:onResponse(message)
		if not message.re then
			return
		end
		local sent = self.ackMessages[message.re]
		if not sent then
			return
		end
		self.ackMessages[message.re] = nil
		if message.data.ok == true then
			self.owner:confirmOutbox(sent.batch)
		else
			-- Kept and sent again (acks are idempotent)
			self.owner:returnToOutbox(sent.batch)
			self:debug("An ack batch was not accepted; it is sent again.")
			self:signalAcks()
		end
	end

	function Session:logError(message)
		local code = type(message.data.code) == "string" and message.data.code or "?"
		if code == "server_token_invalid" then
			-- close 4001 follows and is logged once by the owner
			self.errorCode = P.CLOSE.TOKEN_INVALID
			return
		end
		if code == "store_unavailable" then
			self.errorCode = P.CLOSE.STORE_UNAVAILABLE
		end
		self.game.logWarning("[Crafter] The backend rejected a message (" .. code .. ").")
	end

	-- Loops -----------------------------------------------------------------------------------------------------------

	function Session:schedulePing()
		self:after(self.interval, function()
			local online = self.owner:safeOnlinePlayers()
			self:send(self:newMessage(TYPES.ping, {
				online = #online,
				maxPlayers = (self.owner.lastInfo or self.info).maxPlayers or 0,
			}))
			-- Missed a join / quit: send the full list again
			if self.accepted[CAPS.players] and not self:sameAsReported(online) then
				self:sendSnapshot(online)
			end
			self:schedulePing()
		end)
	end

	function Session:scheduleWatchdog()
		local step = math.max(20, math.min(1000, math.floor(self.timeout / 5)))
		self:after(step, function()
			if self:now() - (self.lastInbound or self:now()) > self.timeout then
				self.game.logWarning(
					"[Crafter] No message from the backend for " .. math.floor(self.timeout / 1000) .. " s; reconnecting."
				)
				return self:abort({ failure = "no message for " .. math.floor(self.timeout / 1000) .. " s" })
			end
			self:scheduleWatchdog()
		end)
	end

	--- Acks that are ready within the batch window go in one message.
	function Session:signalAcks()
		if self.ended or not self.welcomed or self.ackScheduled then
			return
		end
		self.ackScheduled = true
		self:after(self.options.ackBatchDelayMs, function()
			self.ackScheduled = false
			self:flushAcks()
		end)
	end

	function Session:flushAcks()
		while not self.ended do
			local id = self.ids.next()
			local batch = self.owner:takeOutbox(self.maxBatch, self.maxBatch, self.carrier .. id)
			if #batch == 0 then
				return
			end
			local acks, nacks = C.json.array({}), C.json.array({})
			for _, entry in ipairs(batch) do
				if entry.isNack then
					nacks[#nacks + 1] = C.json.object({ commandId = entry.commandId, reason = entry.status })
				else
					acks[#acks + 1] = C.json.object({ commandId = entry.commandId, status = entry.status })
				end
			end
			self.ackMessages[id] = { batch = batch }
			local message = { type = TYPES.ack, id = id, ts = self.env.unixMs(), data = { acks = acks, nacks = nacks } }
			if not self:send(message) then
				self.ackMessages[id] = nil
				self.owner:returnToOutbox(batch)
				return
			end
			-- No response in time: back to the outbox and sent again
			self:after(self.options.ackResponseTimeoutMs, function()
				local sent = self.ackMessages[id]
				if sent then
					self.ackMessages[id] = nil
					self.owner:returnToOutbox(sent.batch)
					self:signalAcks()
				end
			end)
		end
	end

	-- Players ---------------------------------------------------------------------------------------------------------

	function Session:playerJson(player)
		local identityOf = C.Delivery.identityOf
		local isSteam = type(player.steamId64) == "string" and player.steamId64 ~= ""
		return C.json.object({
			identity = C.json.object({
				type = isSteam and self.identityType or "game_account",
				value = identityOf(player),
			}),
			name = player.name,
		})
	end

	function Session:sendPlayerEvent(name, player)
		if not self.welcomed or not self.accepted[CAPS.players] then
			return
		end
		local id = C.Delivery.identityOf(player)
		if not id or id == "" then
			return
		end
		if name == "player.join" then
			self.reported[id] = true
		else
			self.reported[id] = nil
		end
		self:send(self:newMessage(TYPES.event, self:playerJson(player), nil, name))
	end

	function Session:sameAsReported(online)
		local ids = {}
		local count = 0
		for _, p in ipairs(online) do
			local id = C.Delivery.identityOf(p)
			if id and id ~= "" and not ids[id] then
				ids[id] = true
				count = count + 1
			end
		end
		for id in pairs(self.reported) do
			if not ids[id] then
				return false
			end
			count = count - 1
		end
		return count == 0
	end

	--- players.snapshot (max 1000 players and within the message size limit).
	function Session:sendSnapshot(online)
		local players = {}
		for _, p in ipairs(online) do
			local id = C.Delivery.identityOf(p)
			if id and id ~= "" and #players < 1000 then
				players[#players + 1] = p
			end
		end
		self.reported = {}
		for _, p in ipairs(players) do
			self.reported[C.Delivery.identityOf(p)] = true
		end
		local count = #players
		while true do
			local list = C.json.array({})
			for i = 1, count do
				list[i] = self:playerJson(players[i])
			end
			local message = self:newMessage(TYPES.event, {
				players = list,
				maxPlayers = (self.owner.lastInfo or self.info).maxPlayers or 0,
			}, nil, "players.snapshot")
			if count == 0 or #E.serialize(message) <= self.maxMessageBytes then
				self:send(message)
				return
			end
			count = math.floor(count / 2)
		end
	end

	-- Requests (backend -> connector) ---------------------------------------------------------------------------------

	local function failure(code, message)
		return { ok = false, error = C.json.object({ code = code, message = message }) }
	end

	local RequestFailure = {}

	local function fail(code, message)
		error(setmetatable({ code = code, message = message }, RequestFailure), 0)
	end

	function Session:handleRequest(request)
		local data
		if self.openRequests >= MAX_OPEN_REQUESTS then
			data = failure("busy", "Too many open requests")
		else
			self.openRequests = self.openRequests + 1
			local ok, result = pcall(self.executeRequest, self, request.name or "", request.data)
			self.openRequests = self.openRequests - 1
			if ok then
				data = { ok = true, result = C.json.object(result) }
			elseif type(result) == "table" and getmetatable(result) == RequestFailure then
				data = failure(result.code, result.message)
			else
				data = failure("failed", "The request failed on the game server")
				self:debug("Request " .. tostring(request.name) .. " failed: " .. tostring(result))
			end
		end
		self:send(self:newMessage(TYPES.response, data, request.id))
	end

	function Session:executeRequest(name, data)
		local game = self.game
		local capability = METHOD_CAPABILITIES[name]
		local supported = false
		for _, cap in ipairs(self.owner:supportedCapabilities()) do
			if cap == capability then
				supported = true
			end
		end
		if not capability or not supported then
			fail("unknown_method", name .. " is not supported")
		end
		if not self.accepted[capability] then
			fail("capability_missing", capability .. " was not accepted for this session")
		end

		if name == "player.online" then
			local identity = type(data.identity) == "table" and data.identity or {}
			local id = identity.value
			if type(id) ~= "string" or id == "" then
				fail("invalid_params", "identity.value is required")
			end
			local player = C.Delivery.findOnline(id, game.onlinePlayers())
			local result = { online = player ~= nil }
			if player then
				result.name = player.name
			end
			return result
		elseif name == "players.list" then
			local list = C.json.array({})
			for _, p in ipairs(game.onlinePlayers()) do
				local id = C.Delivery.identityOf(p)
				if id and id ~= "" and #list < 1000 then
					list[#list + 1] = self:playerJson(p)
				end
			end
			return { players = list, maxPlayers = (self.owner:safeServerInfo().maxPlayers or 0) }
		elseif name == "server.status" then
			local status
			if game.serverStatus then
				status = game.serverStatus()
			else
				local info = self.owner:safeServerInfo()
				status = { online = #game.onlinePlayers(), maxPlayers = info.maxPlayers, gameVersion = info.gameVersion }
			end
			local result = { online = status.online or 0, maxPlayers = status.maxPlayers or 0 }
			result.gameVersion = status.gameVersion
			result.map = status.map
			if status.uptimeSeconds then
				result.uptimeSeconds = math.floor(status.uptimeSeconds)
			end
			if status.tps then
				result.tps = math.floor(status.tps * 10 + 0.5) / 10
			end
			return result
		elseif name == "console.exec" then
			local command = data.command
			if not T.isSafeConsoleInput(command) then
				fail("invalid_params", "command must be one line without control characters")
			end
			command = command:gsub("^%s+", ""):gsub("%s+$", "")
			local lines = game.runConsole(command) or {}
			game.logInfo("[Crafter] Ran a console command from the Crafter panel.")
			return Session.consoleResult(lines)
		end
		fail("unknown_method", name .. " is not supported")
	end

	--- At most 200 lines and 16 KiB of output.
	function Session.consoleResult(lines)
		local output = C.json.array({})
		local bytes = 0
		local truncated = false
		for _, line in ipairs(lines) do
			line = tostring(line or "")
			if #output >= MAX_CONSOLE_LINES or bytes + #line > MAX_CONSOLE_BYTES then
				truncated = true
				break
			end
			output[#output + 1] = line
			bytes = bytes + #line
		end
		return { output = output, truncated = truncated }
	end

	C.Session = Session
end
