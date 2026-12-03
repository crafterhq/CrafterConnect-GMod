-- The protocol loop (backend game-connectors.md): WebSocket protocol 3 (section 9) as the primary transport with
-- automatic fallback to HTTP long-poll (sections 4.3-4.5), commands with {variables}, ack / nack through an outbox,
-- and a persisted journal plus an in-flight set so a command runs at most once whichever transport delivers it.
-- Behaviour follows DeliveryService in shared/Crafter.Connectors.Core.
--
-- Garry's Mod runs Lua on one thread: timers, HTTP callbacks and GWSockets callbacks all arrive on the main thread,
-- so commands already run on the game thread. Pushed commands still go through a work queue (never run inside the
-- socket callback) that runs them one at a time with commandDelayMs between them.
--
-- env (platform layer):
--   clock() -> ms (monotonic)            unixMs() -> ms (envelope ts)       random() -> [0, 1)
--   timer(ms, fn)                        http(request, onResponse, onFailure)
--   noWebSocketReason (optional text for crafter_status when websocket is nil)
--   websocket(url, headers, handlers) -> socket { open(), write(text), close(), closeNow() } or nil when the
--     WebSocket module is not installed; handlers: onConnected(), onMessage(text), onError(message),
--     onDisconnected(reasonOrCode)
--   fs { read, write, delete, rename, mkdir }
-- game (adapter):
--   game, platform, pluginVersion, dataDirectory
--   onlinePlayers() -> { { steamId64, name, userId } }      execute(command, onlinePlayer|nil) (errors when it fails)
--   serverInfo() -> { name, host, port, gameVersion, maxPlayers }
--   serverStatus() (optional) -> { online, maxPlayers, gameVersion, map, uptimeSeconds, tps }
--   consoleEnabled() (optional), runConsole(command) -> { lines }
--   saveToken(token, serverId), logInfo(msg), logWarning(msg), logError(msg)
return function(C)
	local S, T, P = C.settings, C.template, C.policy

	local Delivery = {}
	Delivery.__index = Delivery

	local HEARTBEAT_EVERY_MS = 30000
	local MAX_HELD = 1000
	local MAX_HTTP_PLAYER_EVENTS = 200

	--- settings: function returning the current settings table. options: overrides of C.policy.defaultOptions().
	function Delivery.new(env, game, settings, options)
		local self = setmetatable({}, Delivery)
		self.env = env
		self.game = game
		self.settings = settings
		self.options = P.options(options)
		self.policy = P.newPolicy(self.options, env.random)
		self.api = C.Api.new(env, settings, Delivery.userAgent(game))
		self.api.webSocketAvailable = env.websocket ~= nil
		self.journal = C.Journal.new(env.fs, game.dataDirectory)
		self.gen = 0
		self.active = false
		self.mode = "stopped"
		self.revoked = false
		self.outbox = {}
		self.inFlight = {}
		self.held = {}
		self.queue = {}
		self.pumping = false
		self.httpPlayerEvents = {}
		self.lastOnline = {}
		self.lastHeartbeat = nil
		self.helloSent = false
		self.httpBackoffMs = 0
		self.sessionCounter = 0
		self.session = nil
		self.nextProbeAt = nil
		return self
	end

	function Delivery.userAgent(game)
		return "CrafterConnector/" .. game.pluginVersion .. " (" .. game.game .. "; " .. game.platform .. ")"
	end

	function Delivery:now()
		return self.env.clock()
	end

	function Delivery:debug(line)
		if self.settings().debug then
			self.game.logInfo("[Crafter] " .. line)
		end
	end

	--- Runs fn after ms unless the service was stopped or restarted in the meantime.
	function Delivery:after(ms, fn)
		local gen = self.gen
		self.env.timer(math.max(0, ms or 0), function()
			if self.gen == gen and self.active then
				fn()
			end
		end)
	end

	function Delivery:isRunning()
		return self.active
	end

	--- "ws", "http" or "stopped".
	function Delivery:currentMode()
		return self.active and self.mode or "stopped"
	end

	function Delivery:webSocketAllowed()
		return S.useWebSocket(self.settings()) and self.env.websocket ~= nil
	end

	--- One line for crafter_status: transport and session, never the token.
	function Delivery:transportStatus()
		if self.revoked then
			return "stopped (token revoked)"
		end
		local mode = self:currentMode()
		if mode == "ws" then
			local session = self.session
			if session and session.welcomed then
				return "websocket (session " .. (session.sessionId or "?") .. ")"
			end
			return "websocket (connecting)"
		elseif mode == "http" then
			if not S.useWebSocket(self.settings()) then
				return "http long-poll (transport: http)"
			end
			if self.env.websocket == nil then
				return "http long-poll (" .. (self.env.noWebSocketReason or "GWSockets not installed") .. ")"
			end
			if self.nextProbeAt then
				local minutes = math.ceil((self.nextProbeAt - self:now()) / 60000)
				if minutes > 0 then
					return "http long-poll (WebSocket retry in " .. minutes .. " min)"
				end
			end
			return "http long-poll (trying WebSocket)"
		end
		return "stopped"
	end

	function Delivery:start()
		self:stop()
		local settings = self.settings()
		if not settings.serverToken or settings.serverToken == "" then
			self.game.logWarning(
				"[Crafter] Not linked yet. Create a link code in the Crafter panel and run crafter_connect <CODE> on the server console."
			)
			return
		end
		self.gen = self.gen + 1
		self.active = true
		self.revoked = false
		self.revokedLogged = false
		self.helloSent = false
		self.policy:reset()
		self.nextProbeAt = nil
		local transport
		if self:webSocketAllowed() then
			self.mode = "ws"
			transport = "websocket with http fallback"
			self:openSession(false)
		else
			self.mode = "http"
			transport = S.useWebSocket(settings) and "http long-poll (GWSockets not installed)" or "http long-poll"
			self:startHttp()
		end
		self.game.logInfo(
			"[Crafter] Delivery started (token "
				.. S.tokenPrefix(settings.serverToken)
				.. ", transport "
				.. transport
				.. ", online-only "
				.. tostring(settings.onlineOnly)
				.. ")."
		)
	end

	function Delivery:stop()
		if not self.active then
			return
		end
		local session = self.session
		self.active = false
		self.gen = self.gen + 1
		self.mode = "stopped"
		self.session = nil
		self.httpRunning = false
		self.httpStopRequested = true
		self.nextProbeAt = nil
		if session then
			-- Say goodbye (close 1000) so the backend does not wait for the heartbeat timeout
			session:closeForShutdown()
		end
		-- Not acked, so the backend hands these out again; a new start must be able to run them
		self.inFlight = {}
		self.held = {}
		self.queue = {}
		self.pumping = false
		self.drainWaiters = nil
	end

	--- Registers this server with a link code and starts delivering. callback(err, result).
	function Delivery:connect(code, callback)
		local info = self:safeServerInfo()
		local trimmed = tostring(code or ""):gsub("^%s+", ""):gsub("%s+$", "")
		self.api:connect(trimmed, self.game.game, self.game.platform, self.game.pluginVersion, info, function(err, result)
			if err then
				return callback(err)
			end
			self.game.saveToken(result.serverToken, result.serverId)
			self.game.logInfo(
				'[Crafter] Linked to store "'
					.. (result.storeName or "?")
					.. '" (token '
					.. S.tokenPrefix(result.serverToken)
					.. ")."
			)
			self:start()
			callback(nil, result)
		end)
	end

	--- Token revoked (401 or close 4001): stop every transport and log one line.
	function Delivery:revoke()
		if not self.revokedLogged then
			self.revokedLogged = true
			self.game.logError(
				"[Crafter] The server token was revoked (server removed or reconnected). Run crafter_connect with a new link code."
			)
		end
		self:stop()
		self.revoked = true
	end

	-- Capabilities -----------------------------------------------------------------------------------------------------

	function Delivery:consoleEnabled()
		return self.settings().console == true
			and self.game.runConsole ~= nil
			and (self.game.consoleEnabled == nil or self.game.consoleEnabled())
	end

	--- Capabilities this connector implements (section 9.10); only these are sent in hello.
	function Delivery:supportedCapabilities()
		local caps = C.envelope.CAPABILITIES
		local list = { caps.players, caps.playerOnline, caps.serverStatus }
		if self:consoleEnabled() then
			list[#list + 1] = caps.console
		end
		return list
	end

	-- Players ----------------------------------------------------------------------------------------------------------

	--- The identity sent in players= / events: SteamID64 on Steam games, otherwise the in-game name.
	function Delivery.identityOf(player)
		if type(player.steamId64) == "string" and player.steamId64 ~= "" then
			return player.steamId64
		end
		return player.name
	end

	function Delivery.findOnline(id, online)
		if type(id) ~= "string" or id == "" then
			return nil
		end
		for _, p in ipairs(online) do
			if p.steamId64 == id then
				return p
			end
		end
		local lower = id:lower()
		for _, p in ipairs(online) do
			if type(p.name) == "string" and p.name:lower() == lower then
				return p
			end
		end
		return nil
	end

	function Delivery:safeOnlinePlayers()
		local ok, online = pcall(self.game.onlinePlayers)
		if ok and type(online) == "table" then
			self.lastOnline = online
			return online
		end
		return self.lastOnline
	end

	function Delivery:safeServerInfo()
		local ok, info = pcall(self.game.serverInfo)
		if ok and type(info) == "table" then
			self.lastInfo = info
			return info
		end
		return self.lastInfo or {}
	end

	--- Call from the player-joined hook. Sends player.join (or a player_join event over HTTP) and runs commands held
	--- for this player.
	function Delivery:notifyPlayerJoined(player)
		if not player or not self.active then
			return
		end
		local id = Delivery.identityOf(player)
		if not id or id == "" then
			return
		end
		local current = {}
		for _, p in ipairs(self.lastOnline) do
			if Delivery.identityOf(p) ~= id then
				current[#current + 1] = p
			end
		end
		current[#current + 1] = player
		self.lastOnline = current
		local session = self.session
		if session and session.welcomed then
			session:sendPlayerEvent("player.join", player)
		elseif self.mode == "http" then
			self:queueHttpPlayerEvent("player_join", player)
		end
		self:releaseHeld()
	end

	--- Call from the player-left hook.
	function Delivery:notifyPlayerLeft(player)
		if not player or not self.active then
			return
		end
		local id = Delivery.identityOf(player)
		if not id or id == "" then
			return
		end
		local current = {}
		for _, p in ipairs(self.lastOnline) do
			if Delivery.identityOf(p) ~= id then
				current[#current + 1] = p
			end
		end
		self.lastOnline = current
		local session = self.session
		if session and session.welcomed then
			session:sendPlayerEvent("player.quit", player)
		elseif self.mode == "http" then
			self:queueHttpPlayerEvent("player_left", player)
		end
	end

	function Delivery:queueHttpPlayerEvent(name, player)
		local events = self.httpPlayerEvents
		if #events >= MAX_HTTP_PLAYER_EVENTS then
			table.remove(events, 1)
		end
		events[#events + 1] = { event = name, data = { steamId = player.steamId64, username = player.name } }
	end

	-- Supervisor -------------------------------------------------------------------------------------------------------

	--- Opens a WebSocket session. probe = true while HTTP long-poll is the active transport.
	function Delivery:openSession(probe)
		self.sessionCounter = self.sessionCounter + 1
		local gen = self.gen
		local session
		session = C.Session.new(self, self.sessionCounter, function()
			-- welcome
			if probe and self.gen == gen then
				self.mode = "ws"
				self.nextProbeAt = nil
				-- The running long poll finishes and its commands run, then the HTTP loop stops
				self.httpStopRequested = true
				self.game.logInfo("[Crafter] WebSocket is back; leaving HTTP long-poll mode.")
			end
		end, function(outcome)
			if self.session == session then
				self.session = nil
			end
			if self.gen ~= gen or not self.active then
				return
			end
			self:onSessionEnd(outcome, probe)
		end)
		self.session = session
		session:run()
	end

	function Delivery:onSessionEnd(outcome, probe)
		local code = P.effectiveCode(outcome)
		if probe and not outcome.welcomed then
			if code == P.CLOSE.TOKEN_INVALID then
				return self:revoke()
			end
			local delay = code == P.CLOSE.PROTOCOL_UNSUPPORTED and self.options.protocolUnsupportedRetryMs
				or self.options.fallbackProbeIntervalMs
			self:debug(
				"WebSocket probe failed (" .. (outcome.failure or ("close " .. code)) .. "); staying on HTTP."
			)
			return self:scheduleProbe(delay)
		end
		if probe then
			self.policy:reset()
		end
		local decision = self.policy:decide(outcome)
		if decision.warning then
			self.game.logWarning(decision.warning)
		end
		if decision.action == "stop" then
			return self:revoke()
		end
		if decision.action == "http" then
			self.mode = "http"
			self:startHttp()
			return self:scheduleProbe(decision.delayMs)
		end
		if self.settings().debug or outcome.welcomed then
			self.game.logInfo(
				"[Crafter] WebSocket closed ("
					.. (outcome.failure or ("code " .. code))
					.. "); reconnecting in "
					.. math.max(1, math.floor(decision.delayMs / 1000 + 0.5))
					.. "s."
			)
		end
		self:after(decision.delayMs, function()
			self:openSession(false)
		end)
	end

	function Delivery:scheduleProbe(delayMs)
		local at = self:now() + delayMs
		self.nextProbeAt = at
		self:after(delayMs, function()
			if self.mode == "http" and self.nextProbeAt == at and not self.session then
				self:openSession(true)
			end
		end)
	end

	-- HTTP long-poll ---------------------------------------------------------------------------------------------------

	function Delivery:startHttp()
		if self.httpRunning then
			-- Still finishing its last long poll after a switch: keep it
			self.httpStopRequested = false
			return
		end
		self.httpRunning = true
		self.httpStopRequested = false
		self.helloSent = false
		self.httpBackoffMs = 0
		self:httpLoop()
	end

	function Delivery:httpLoop()
		if not self.active or self.revoked or self.httpStopRequested then
			self.httpRunning = false
			return
		end
		local gen = self.gen
		self:cycle(function(err)
			if self.gen ~= gen or not self.active then
				return
			end
			local settings = self.settings()
			local delay = 0
			if not err then
				self.httpBackoffMs = 0
				delay = self.api.lastNextPollMs or 0
				if self.lastPollWait == 0 then
					-- No long poll: pace the loop by pollIntervalSeconds
					delay = math.max(delay, S.effectivePollSeconds(settings) * 1000)
				end
			elseif err.kind == "revoked" then
				self.httpRunning = false
				return self:revoke()
			elseif err.kind == "rate_limited" or err.kind == "http" or err.kind == "network" then
				self.httpBackoffMs = S.nextBackoff(self.httpBackoffMs)
				local floor = S.effectivePollSeconds(settings) * 1000
				delay = math.max(self.httpBackoffMs, floor)
				self.game.logWarning(
					"[Crafter] API unreachable (" .. err.kind .. "); retrying in " .. math.floor(delay / 1000) .. "s."
				)
			else
				delay = S.effectivePollSeconds(settings) * 1000
				self.game.logError("[Crafter] Delivery cycle failed: " .. tostring(err.message or err.kind or err))
			end
			-- Always through a timer: no recursion, and the game gets its frame between cycles
			self:after(delay, function()
				self:httpLoop()
			end)
		end)
	end

	--- One HTTP cycle: events, pending acks, long poll, run, ack. done(err).
	function Delivery:cycle(done)
		local settings = self.settings()
		local online = self:safeOnlinePlayers()
		local playerEvents = {}
		for i = 1, math.min(48, #self.httpPlayerEvents) do
			playerEvents[i] = self.httpPlayerEvents[i]
		end
		local now = self:now()
		local beat = not self.helloSent or not self.lastHeartbeat or now - self.lastHeartbeat >= HEARTBEAT_EVERY_MS

		local function poll()
			local filter = nil
			if settings.onlineOnly then
				filter = {}
				for _, p in ipairs(online) do
					local id = Delivery.identityOf(p)
					if id and id ~= "" then
						filter[#filter + 1] = id
					end
				end
			end
			-- settings.pollWaitSeconds (optional): 0 polls without waiting, every pollIntervalSeconds
			local wait = tonumber(settings.pollWaitSeconds)
			if wait == nil then
				wait = self.options.longPollWaitSeconds
			end
			self.lastPollWait = wait
			self.api:poll(filter, wait, function(err, commands)
				if err then
					return done(err)
				end
				if #commands == 0 then
					return done(nil)
				end
				self:debug(#commands .. " command(s) received.")
				self:runBatch(commands, function()
					self:flushAcksOverHttp(done)
				end)
			end)
		end

		local function acks()
			self:flushAcksOverHttp(function(err)
				if err then
					return done(err)
				end
				poll()
			end)
		end

		if not beat and #playerEvents == 0 then
			return acks()
		end
		local info = self:safeServerInfo()
		local events = {}
		if not self.helloSent then
			events[#events + 1] = {
				event = "hello",
				data = {
					platform = self.game.platform,
					version = self.game.pluginVersion,
					protocol = 2,
					gameVersion = info.gameVersion,
					capabilities = C.json.array({}),
				},
			}
		end
		if beat then
			events[#events + 1] = { event = "heartbeat", data = { online = #online, maxPlayers = info.maxPlayers or 0 } }
		end
		for _, e in ipairs(playerEvents) do
			events[#events + 1] = e
		end
		self.api:sendEvents(events, function(err)
			if err then
				return done(err)
			end
			for _ = 1, math.min(#playerEvents, #self.httpPlayerEvents) do
				table.remove(self.httpPlayerEvents, 1)
			end
			self.helloSent = true
			if beat then
				self.lastHeartbeat = self:now()
			end
			acks()
		end)
	end

	--- Acks from the previous cycle (or a closed WebSocket) go out over HTTP. done(err).
	function Delivery:flushAcksOverHttp(done)
		local batch = self:takeOutbox(200, 200, "http")
		if #batch == 0 then
			return done(nil)
		end
		local acks, nacks = {}, {}
		for _, entry in ipairs(batch) do
			if entry.isNack then
				nacks[#nacks + 1] = C.json.object({ commandId = entry.commandId, reason = entry.status })
			else
				acks[#acks + 1] = C.json.object({ commandId = entry.commandId, status = entry.status })
			end
		end
		self.api:sendAcks(acks, nacks, function(err)
			if err then
				self:returnToOutbox(batch)
				return done(err)
			end
			self:confirmOutbox(batch)
			done(nil)
		end)
	end

	-- Outbox -----------------------------------------------------------------------------------------------------------

	function Delivery:addToOutbox(commandId, isNack, status)
		self.outbox[#self.outbox + 1] = { commandId = commandId, isNack = isNack, status = status }
		if self.session then
			self.session:signalAcks()
		end
	end

	function Delivery:ack(commandId)
		self:addToOutbox(commandId, false, "executed")
	end

	function Delivery:nack(commandId, reason)
		self:addToOutbox(commandId, true, reason)
	end

	--- Marks up to maxAcks + maxNacks waiting entries as carried by carrier.
	function Delivery:takeOutbox(maxAcks, maxNacks, carrier)
		local taken = {}
		local acks, nacks = 0, 0
		for _, entry in ipairs(self.outbox) do
			if entry.sentIn == nil then
				if entry.isNack and nacks < maxNacks then
					nacks = nacks + 1
					entry.sentIn = carrier
					taken[#taken + 1] = entry
				elseif not entry.isNack and acks < maxAcks then
					acks = acks + 1
					entry.sentIn = carrier
					taken[#taken + 1] = entry
				end
			end
		end
		return taken
	end

	function Delivery:confirmOutbox(batch)
		local remove = {}
		for _, entry in ipairs(batch) do
			remove[entry] = true
		end
		local kept = {}
		for _, entry in ipairs(self.outbox) do
			if not remove[entry] then
				kept[#kept + 1] = entry
			end
		end
		self.outbox = kept
	end

	function Delivery:returnToOutbox(batch)
		for _, entry in ipairs(batch) do
			entry.sentIn = nil
		end
	end

	--- Puts back everything a closed WebSocket session was carrying.
	function Delivery:returnCarrier(prefix)
		for _, entry in ipairs(self.outbox) do
			if entry.sentIn and entry.sentIn:sub(1, #prefix) == prefix then
				entry.sentIn = nil
			end
		end
	end

	function Delivery:outboxCount()
		return #self.outbox
	end

	function Delivery:heldCount()
		return #self.held
	end

	-- Command handling -------------------------------------------------------------------------------------------------

	--- Dedupe step of section 9.5: connector actions are nacked, journaled ids are acked again, ids already in flight
	--- are ignored. Returns true when the caller now owns the command (it is in the in-flight set).
	function Delivery:claim(command)
		local id = command.commandId
		if type(id) ~= "string" or id == "" then
			return false
		end
		if command.connector ~= nil then
			self:nack(id, "connector_unsupported")
			return false
		end
		if self.journal:contains(id) then
			-- Ran before but the ack was lost: ack again, never run twice
			self:ack(id)
			return false
		end
		if self.inFlight[id] then
			self:debug(id .. " is already being handled; duplicate ignored.")
			return false
		end
		self.inFlight[id] = true
		return true
	end

	function Delivery:release(commandId)
		self.inFlight[commandId] = nil
	end

	--- Runs a claimed command. Returns keep (stays in flight: held for an offline player), executed.
	function Delivery:runClaimed(command, online, settings, hold)
		local id = command.commandId
		local identity = type(command.identity) == "table" and command.identity or nil
		if identity and identity.type == "steam64" and not T.isValidSteamId64(identity.value) then
			self:nack(id, "player_identity_invalid")
			return false, false
		end

		local target = T.commandIdentity(command)
		local player = Delivery.findOnline(target, online)
		local hasPlayer = target ~= nil and target ~= ""
		local needsOnline = hasPlayer
			and (command.requireOnline == true or settings.onlineOnly == true or T.uses(command.command, T.ONLINE_VARIABLES))
		if needsOnline and not player then
			-- Not an error: no ack. HTTP: the backend hands it out again after the ack timeout. WebSocket: held here and
			-- run when the player joins (redeliveries of it are ignored as in flight).
			self:debug(id .. " waits for the player to come online.")
			if not hold then
				return false, false
			end
			if #self.held >= MAX_HELD then
				local dropped = table.remove(self.held, 1)
				self.inFlight[dropped.commandId] = nil
			end
			self.held[#self.held + 1] = command
			return true, false
		end

		local rendered, failure = T.render(command.command, T.values(command, player))
		if not rendered then
			self:nack(id, failure or "unsafe_variable")
			self.game.logWarning("[Crafter] " .. id .. " rejected (" .. tostring(failure) .. ").")
			return false, false
		end

		local ok = pcall(self.game.execute, rendered, player)
		if not ok then
			-- Logged by id only: the command may contain player data
			self:nack(id, "command_failed")
			self.game.logWarning("[Crafter] " .. id .. " failed: the console command raised an error.")
			return false, false
		end
		self.journal:add(id)
		self:ack(id)
		self.game.logInfo("[Crafter] Delivered " .. id .. ".")
		return false, true
	end

	--- Queues work items; the queue runs them one at a time.
	function Delivery:enqueue(item)
		self.queue[#self.queue + 1] = item
		self:pump()
	end

	--- A command pushed over the WebSocket (never run on the socket callback itself).
	function Delivery:enqueuePush(command)
		self:enqueue({ command = command, hold = true })
	end

	--- Commands of one HTTP poll; done() after the last one ran (or was skipped).
	function Delivery:runBatch(commands, done)
		local batch = { remaining = #commands, done = done }
		for _, command in ipairs(commands) do
			self.queue[#self.queue + 1] = { command = command, hold = false, batch = batch }
		end
		self:pump()
	end

	--- Moves held commands back to the queue; it checks again whether their player is online.
	function Delivery:releaseHeld()
		if #self.held == 0 then
			return
		end
		local held = self.held
		self.held = {}
		for _, command in ipairs(held) do
			self.queue[#self.queue + 1] = { command = command, hold = true, claimed = true }
		end
		self:pump()
	end

	function Delivery:pump()
		if self.pumping or not self.active then
			return
		end
		self.pumping = true
		local gen = self.gen
		-- Next frame: the caller (socket or HTTP callback) returns first
		self:after(0, function()
			self:pumpNext(gen)
		end)
	end

	function Delivery:pumpNext(gen)
		while true do
			if self.gen ~= gen or not self.active then
				return
			end
			local item = table.remove(self.queue, 1)
			if not item then
				self.pumping = false
				return
			end
			local executed = self:runItem(item)
			if item.batch then
				item.batch.remaining = item.batch.remaining - 1
				if item.batch.remaining == 0 then
					item.batch.done()
				end
			end
			local delay = S.effectiveCommandDelayMs(self.settings())
			if executed and delay > 0 and #self.queue > 0 then
				self:after(delay, function()
					self:pumpNext(gen)
				end)
				return
			end
		end
	end

	function Delivery:runItem(item)
		local command = item.command
		if not item.claimed and not self:claim(command) then
			return false
		end
		local online = self:safeOnlinePlayers()
		local ok, keep, executed = pcall(self.runClaimed, self, command, online, self.settings(), item.hold)
		if not ok then
			self.game.logError("[Crafter] " .. tostring(command.commandId) .. " could not be handled: " .. tostring(keep))
			keep, executed = false, false
		end
		if not keep then
			self:release(command.commandId)
		end
		return executed
	end

	C.Delivery = Delivery
end
