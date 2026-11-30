-- Fakes for the busted suite: a virtual clock, an in-memory data folder, a fake game, and a fake Crafter backend that
-- speaks the HTTP plugin API (section 4) and WebSocket protocol 3 (section 9) over one shared command queue.
-- Same role as tests/Crafter.Connectors.Core.Tests/Fakes in the C# suite.
local Fakes = {}

local function loadCore()
	local init = dofile("lua/crafter/core/init.lua")
	return init(function(name)
		return dofile("lua/crafter/core/" .. name .. ".lua")
	end)
end
Fakes.loadCore = loadCore

local C = loadCore()
Fakes.C = C
local json = C.json

Fakes.STEAM = "76561198000000001"
Fakes.STEAM2 = "76561198000000002"
Fakes.TOKEN = "cct_Ab12cdEFghIJklMNopQR"

-- Virtual clock --------------------------------------------------------------------------------------------------

local Scheduler = {}
Scheduler.__index = Scheduler

function Fakes.scheduler()
	return setmetatable({ now = 1000000, timers = {}, seq = 0 }, Scheduler)
end

function Scheduler:timer(ms, fn)
	self.seq = self.seq + 1
	self.timers[#self.timers + 1] = { at = self.now + (ms or 0), seq = self.seq, fn = fn }
end

--- Runs every timer due within ms (including timers scheduled while running), in time order.
function Scheduler:advance(ms)
	local target = self.now + (ms or 0)
	local guard = 0
	while true do
		local best, index
		for i, t in ipairs(self.timers) do
			if t.at <= target and (not best or t.at < best.at or (t.at == best.at and t.seq < best.seq)) then
				best, index = t, i
			end
		end
		if not best then
			break
		end
		table.remove(self.timers, index)
		if best.at > self.now then
			self.now = best.at
		end
		best.fn()
		guard = guard + 1
		if guard > 200000 then
			error("scheduler: runaway timers")
		end
	end
	self.now = target
end

function Scheduler:run()
	self:advance(0)
end

-- Data folder ----------------------------------------------------------------------------------------------------

function Fakes.memoryFs()
	local files = {}
	local fs = { files = files, dirs = {}, writes = 0 }
	function fs.read(path)
		return files[path]
	end
	function fs.write(path, text)
		fs.writes = fs.writes + 1
		files[path] = text
		return true
	end
	function fs.delete(path)
		files[path] = nil
	end
	function fs.rename(from, to)
		if files[from] == nil or files[to] ~= nil then
			return false
		end
		files[to] = files[from]
		files[from] = nil
		return true
	end
	function fs.mkdir(path)
		fs.dirs[path] = true
	end
	return fs
end

-- Game -----------------------------------------------------------------------------------------------------------

function Fakes.game(settings)
	local game = {
		game = "gmod",
		platform = "gmod",
		pluginVersion = "1.0.0",
		dataDirectory = "crafter",
		players = {},
		executed = {},
		failing = {},
		infos = {},
		warnings = {},
		errors = {},
		consoleRuns = {},
		saved = nil,
	}
	function game.onlinePlayers()
		local copy = {}
		for i, p in ipairs(game.players) do
			copy[i] = p
		end
		return copy
	end
	function game.execute(command)
		for pattern in pairs(game.failing) do
			if command:find(pattern, 1, true) then
				error("console rejected the command")
			end
		end
		game.executed[#game.executed + 1] = command
	end
	function game.serverInfo()
		return { name = "Test", host = "203.0.113.10", port = 27015, gameVersion = "2024.10.29", maxPlayers = 32 }
	end
	function game.runConsole(command)
		game.consoleRuns[#game.consoleRuns + 1] = command
		return game.consoleOutput or { "ok" }
	end
	function game.saveToken(token, serverId)
		game.saved = { token = token, serverId = serverId }
		settings.serverToken = token
	end
	function game.logInfo(message)
		game.infos[#game.infos + 1] = message
	end
	function game.logWarning(message)
		game.warnings[#game.warnings + 1] = message
	end
	function game.logError(message)
		game.errors[#game.errors + 1] = message
	end
	function game.join(steamId, name, userId)
		local p = { steamId64 = steamId, name = name, userId = userId or "7" }
		game.players[#game.players + 1] = p
		return p
	end
	function game.leave(steamId)
		for i, p in ipairs(game.players) do
			if p.steamId64 == steamId then
				table.remove(game.players, i)
				return p
			end
		end
	end
	--- Every log line (to check that the token never appears).
	function game.allLogs()
		local all = {}
		for _, list in ipairs({ game.infos, game.warnings, game.errors }) do
			for _, line in ipairs(list) do
				all[#all + 1] = line
			end
		end
		return table.concat(all, "\n")
	end
	return game
end

-- Backend --------------------------------------------------------------------------------------------------------

local Backend = {}
Backend.__index = Backend

local function unescape(s)
	return (s:gsub("%%(%x%x)", function(hex)
		return string.char(tonumber(hex, 16))
	end))
end

local function parseUrl(url)
	local path, query = url:match("^https?://[^/]+(/[^?]*)%??(.*)$")
	local params = {}
	for pair in (query or ""):gmatch("[^&]+") do
		local k, v = pair:match("^([^=]*)=?(.*)$")
		params[k] = unescape(v)
	end
	return path, params
end

function Fakes.backend(scheduler)
	local self = setmetatable({}, Backend)
	self.scheduler = scheduler
	self.token = Fakes.TOKEN
	self.linkCode = "K7QM-4XPD"
	self.commands = {}
	self.requests = {}
	self.events = {}
	self.ackCalls = {}
	self.acked = {}
	self.nacked = {}
	self.ackCount = {}
	self.held = {}
	self.failNext = {}
	self.nextPollMs = 0
	self.ackTimeoutMs = 60000
	self.ws = nil
	return self
end

function Backend:command(id, command, player, extra)
	local c = { commandId = id, command = command, player = player }
	if player then
		c.identity = { type = "steam64", value = player }
	end
	for k, v in pairs(extra or {}) do
		c[k] = v
	end
	return c
end

--- Queues a command (wakes long polls, pushes on a welcomed WebSocket).
function Backend:enqueue(data)
	local entry = { data = data, claimedUntil = 0, attempts = 0 }
	self.commands[#self.commands + 1] = entry
	self:wakePolls()
	if self.ws then
		self.ws:pushPending()
	end
	return entry
end

function Backend:isDone(entry)
	local id = entry.data.commandId
	return self.acked[id] or self.nacked[id]
end

function Backend:targetOf(data)
	return (type(data.identity) == "table" and data.identity.value) or data.player
end

--- Claims available commands for a set of online identities (nil = everyone).
function Backend:claim(players, limit, replay)
	local out = {}
	for _, entry in ipairs(self.commands) do
		if #out >= (limit or 50) then
			break
		end
		local target = self:targetOf(entry.data)
		local allowed = players == nil or target == nil or players[target]
		local free = entry.claimedUntil <= self.scheduler.now or (replay and entry.sentByWs)
		if not self:isDone(entry) and allowed and free then
			entry.claimedUntil = self.scheduler.now + self.ackTimeoutMs
			entry.attempts = entry.attempts + 1
			out[#out + 1] = entry
		end
	end
	return out
end

function Backend:respond(onResponse, status, body)
	local text = type(body) == "string" and body or json.encode(body or json.object({}))
	self.scheduler:timer(0, function()
		onResponse(status, text)
	end)
end

function Backend:pollResponse(entries)
	local list = json.array({})
	for i, entry in ipairs(entries) do
		list[i] = entry.data
	end
	return { commands = list, nextPollMs = self.nextPollMs }
end

function Backend:wakePolls()
	local waiting = self.held
	self.held = {}
	for _, poll in ipairs(waiting) do
		if not poll.done then
			local entries = self:claim(poll.players, poll.limit)
			if #entries > 0 then
				poll.done = true
				self:respond(poll.onResponse, 200, self:pollResponse(entries))
			else
				self.held[#self.held + 1] = poll
			end
		end
	end
end

--- The env.http implementation.
function Backend:http(request, onResponse, onFailure)
	local path, params = parseUrl(request.url)
	local record = {
		method = request.method,
		url = request.url,
		path = path,
		params = params,
		headers = request.headers,
		body = request.body and json.decode(request.body) or nil,
	}
	self.requests[#self.requests + 1] = record
	local failure = self.failNext[path] and table.remove(self.failNext[path], 1)
	if failure == "network" then
		self.scheduler:timer(0, function()
			onFailure("Connection refused")
		end)
		return
	elseif failure then
		return self:respond(onResponse, failure, { type = "failure" })
	end

	if path == "/plugin/v2/connect" then
		local body = record.body or {}
		if body.code == "EXPI-RED0" then
			return self:respond(onResponse, 410, { type = "link_code_expired" })
		elseif body.code == "BROK-EN00" then
			return self:respond(onResponse, 500, "<html>oops</html>")
		elseif body.code == "NOTO-KEN0" then
			return self:respond(onResponse, 200, { serverId = "srv_1" })
		elseif body.code ~= self.linkCode then
			return self:respond(onResponse, 400, { type = "link_code_invalid" })
		end
		self.token = "cct_NewToken987654321"
		return self:respond(onResponse, 200, {
			websiteId = "web_1",
			serverId = "srv_1",
			serverToken = self.token,
			identityType = "steam64",
			wsUrl = "wss://api.example.test/website/plugin/wss?protocol=3",
			store = { name = "Example Store" },
		})
	end

	if request.headers.Authorization ~= "Bearer " .. self.token then
		return self:respond(onResponse, 401, { type = "server_token_invalid" })
	end

	if path == "/plugin/v2/commands" then
		local players
		if params.players ~= nil then
			players = {}
			for id in params.players:gmatch("[^,]+") do
				players[id] = true
			end
		end
		local limit = tonumber(params.limit) or 50
		local entries = self:claim(players, limit)
		local wait = tonumber(params.wait) or 0
		if #entries == 0 and wait > 0 then
			local poll = { players = players, limit = limit, onResponse = onResponse }
			self.held[#self.held + 1] = poll
			self.scheduler:timer(wait * 1000, function()
				if not poll.done then
					poll.done = true
					self:respond(onResponse, 200, self:pollResponse({}))
				end
			end)
			return
		end
		return self:respond(onResponse, 200, self:pollResponse(entries))
	elseif path == "/plugin/v2/acks" then
		local body = record.body or {}
		self.ackCalls[#self.ackCalls + 1] = body
		self:applyAcks(body.acks, body.nacks)
		return self:respond(onResponse, 200, { accepted = #(body.acks or {}) + #(body.nacks or {}) })
	elseif path == "/plugin/v2/events" then
		for _, e in ipairs((record.body or {}).events or {}) do
			self.events[#self.events + 1] = e
		end
		return self:respond(onResponse, 200, json.object({}))
	end
	return self:respond(onResponse, 404, { type = "not_found" })
end

function Backend:applyAcks(acks, nacks)
	for _, a in ipairs(acks or {}) do
		self.acked[a.commandId] = a.status
		self.ackCount[a.commandId] = (self.ackCount[a.commandId] or 0) + 1
	end
	for _, n in ipairs(nacks or {}) do
		self.nacked[n.commandId] = n.reason
	end
end

function Backend:requestsTo(path)
	local out = {}
	for _, r in ipairs(self.requests) do
		if r.path == path then
			out[#out + 1] = r
		end
	end
	return out
end

function Backend:eventNames()
	local out = {}
	for _, e in ipairs(self.events) do
		out[#out + 1] = e.event
	end
	return out
end

-- WebSocket backend ----------------------------------------------------------------------------------------------

local Ws = {}
Ws.__index = Ws

--- disconnectStyle: "reason" (GWSockets 1.4+: close reason text), "none" (GWSockets 1.3: no argument), "code".
function Fakes.wsBackend(backend, scheduler)
	local self = setmetatable({}, Ws)
	self.backend = backend
	self.scheduler = scheduler
	self.mode = "accept" -- accept | refuse | hang | no_welcome
	self.disconnectStyle = "reason"
	self.connections = {}
	self.acceptCaps = nil -- nil = accept everything the connector declares
	self.heartbeat = { intervalMs = 25000, timeoutMs = 75000 }
	self.limits = nil
	self.respondToAcks = true
	self.rejectNextAck = false
	self.answerPings = true
	backend.ws = self
	return self
end

function Ws:factory()
	return function(url, headers, handlers)
		return self:open(url, headers, handlers)
	end
end

function Ws:current()
	return self.connections[#self.connections]
end

function Ws:open(url, headers, handlers)
	local ws = self
	local conn = {
		url = url,
		headers = headers,
		handlers = handlers,
		received = {},
		open = false,
		closed = false,
		clientClose = nil,
		online = {},
		number = #self.connections + 1,
	}
	self.connections[#self.connections + 1] = conn
	local socket = {}
	function socket.open()
		ws.scheduler:timer(0, function()
			if ws.mode == "refuse" then
				handlers.onError("Connection refused")
				conn.closed = true
				conn.gone = true
				handlers.onDisconnected(ws.disconnectStyle == "none" and nil or "Connection refused")
				return
			elseif ws.mode == "hang" then
				return
			end
			conn.open = true
			-- The backend checks the token during the upgrade: a bad one gets an error and close 4001, nothing else
			conn.rejected = headers.Authorization ~= "Bearer " .. ws.backend.token
			handlers.onConnected()
			if conn.rejected then
				ws:send(conn, { type = "error", id = "s0", data = { code = "server_token_invalid", message = "Server token is invalid" } })
				ws:close(conn, 4001, "server_token_invalid")
			end
		end)
	end
	function socket.write(text)
		if conn.closed then
			return
		end
		local message = json.decode(text)
		conn.received[#conn.received + 1] = message
		ws:onClientMessage(conn, message, text)
	end
	function socket.close()
		conn.clientClose = "close"
		ws:dropClient(conn)
	end
	function socket.closeNow()
		conn.clientClose = conn.clientClose or "closeNow"
		ws:dropClient(conn)
	end
	return socket
end

function Ws:dropClient(conn)
	if conn.closed then
		return
	end
	conn.closed = true
	conn.open = false
	self.scheduler:timer(0, function()
		conn.gone = true
		conn.handlers.onDisconnected(self.disconnectStyle ~= "none" and "No reason specified" or nil)
	end)
end

function Ws:send(conn, message)
	if conn.closed then
		return
	end
	message.v = message.v or 3
	message.ts = message.ts or self.scheduler.now
	message.data = message.data or json.object({})
	local text = json.encode(message)
	-- Frames sent before a close arrive before the disconnect (timers run in order)
	self.scheduler:timer(0, function()
		if not conn.gone then
			conn.handlers.onMessage(text)
		end
	end)
end

function Ws:sendRaw(conn, text)
	self.scheduler:timer(0, function()
		if not conn.gone then
			conn.handlers.onMessage(text)
		end
	end)
end

--- Backend-side close with a code and reason; the connector sees what its WebSocket module would report.
function Ws:close(conn, code, reason)
	if conn.closed then
		return
	end
	conn.closed = true
	conn.open = false
	conn.serverClose = code
	self.scheduler:timer(0, function()
		conn.gone = true
		local reported
		if self.disconnectStyle == "reason" then
			reported = reason
		elseif self.disconnectStyle == "code" then
			reported = code
		end
		conn.handlers.onDisconnected(reported)
	end)
end

function Ws:onClientMessage(conn, message, text)
	if type(message) ~= "table" or conn.rejected then
		return
	end
	if not conn.hello then
		if message.type ~= "hello" then
			return self:close(conn, 4000, "hello_required")
		end
		conn.hello = message
		if self.protocolUnsupported then
			return self:close(conn, 4004, "protocol_unsupported")
		end
		if self.closeOnHello then
			return self:close(conn, self.closeOnHello, self.closeOnHelloReason or "")
		end
		local resume = message.data.resume or {}
		self.backend:applyAcks(resume.acks, resume.nacks)
		conn.onlineOnly = message.data.onlineOnly == true
		if self.mode == "no_welcome" then
			return
		end
		local accepted = json.array({})
		for _, cap in ipairs(message.data.capabilities or {}) do
			if self.acceptCaps == nil or self.acceptCaps[cap] then
				accepted[#accepted + 1] = cap
			end
		end
		conn.accepted = accepted
		conn.welcomed = true
		self:send(conn, {
			type = "welcome",
			id = "s1",
			re = message.id,
			data = {
				protocol = 3,
				sessionId = "ws_" .. conn.number,
				websiteId = "web_1",
				serverId = "srv_1",
				game = "gmod",
				identityType = "steam64",
				capabilities = accepted,
				heartbeat = self.heartbeat,
				limits = self.limits or { maxMessageBytes = 65536, maxBatch = 100, ratePerSecond = 20, burst = 60 },
			},
		})
		self:pushPending(true)
		return
	end
	local kind = message.type
	if kind == "ack" then
		conn.acks = (conn.acks or 0) + 1
		local data = message.data or {}
		if self.rejectNextAck then
			self.rejectNextAck = false
			return self:send(conn, { type = "response", id = "s_r", re = message.id, data = { ok = false, error = { code = "failed" } } })
		end
		-- respondToAcks = false: the ack message is lost on the way (not applied, no response)
		if not self.respondToAcks then
			return
		end
		self.backend:applyAcks(data.acks, data.nacks)
		if self.respondToAcks then
			self:send(conn, {
				type = "response",
				id = "s_r",
				re = message.id,
				data = { ok = true, result = { accepted = #(data.acks or {}) + #(data.nacks or {}) } },
			})
		end
		self:pushPending()
	elseif kind == "ping" then
		if self.answerPings then
			self:send(conn, { type = "pong", id = "s_p", re = message.id })
		end
	elseif kind == "event" then
		local data = message.data or {}
		if message.name == "players.snapshot" then
			conn.online = {}
			for _, p in ipairs(data.players or {}) do
				conn.online[p.identity.value] = true
			end
		elseif message.name == "player.join" then
			conn.online[data.identity.value] = true
		elseif message.name == "player.quit" then
			conn.online[data.identity.value] = nil
		end
		self:pushPending()
	end
end

--- Pushes what the session may get: replay of commands it was sent (on welcome), then pending ones.
function Ws:pushPending(replay)
	local conn = self:current()
	if not conn or not conn.welcomed or conn.closed then
		return
	end
	local players = conn.onlineOnly and conn.online or nil
	for _, entry in ipairs(self.backend:claim(players, 100, replay)) do
		entry.sentByWs = true
		self:send(conn, { type = "command", id = "s_c" .. entry.data.commandId, data = entry.data })
	end
end

--- Messages the connector sent on a connection, optionally only of one type / name.
function Ws:messages(conn, kind, name)
	local out = {}
	for _, m in ipairs((conn or self:current()).received) do
		if (not kind or m.type == kind) and (not name or m.name == name) then
			out[#out + 1] = m
		end
	end
	return out
end

function Ws:request(conn, name, data)
	conn.requestSeq = (conn.requestSeq or 0) + 1
	local id = "s_q" .. conn.requestSeq
	self:send(conn, { type = "request", id = id, name = name, data = data or json.object({}) })
	return id
end

function Ws:responseTo(conn, id)
	for _, m in ipairs(conn.received) do
		if m.type == "response" and m.re == id then
			return m
		end
	end
end

-- Harness --------------------------------------------------------------------------------------------------------

--- Builds a delivery service against the fakes. opts: { transport, websocket (bool), onlineOnly, token, settings,
--- options }.
function Fakes.harness(opts)
	opts = opts or {}
	local h = {}
	h.C = C
	h.scheduler = Fakes.scheduler()
	h.backend = Fakes.backend(h.scheduler)
	if opts.websocket ~= false then
		h.ws = Fakes.wsBackend(h.backend, h.scheduler)
	end
	h.fs = opts.fs or Fakes.memoryFs()
	h.settings = C.settings.defaults()
	h.settings.apiUrl = "https://api.example.test/"
	h.settings.serverToken = opts.token == nil and Fakes.TOKEN or opts.token
	h.settings.transport = opts.transport or "auto"
	h.settings.commandDelayMs = 0
	if opts.onlineOnly ~= nil then
		h.settings.onlineOnly = opts.onlineOnly
	end
	for k, v in pairs(opts.settings or {}) do
		h.settings[k] = v
	end
	h.game = Fakes.game(h.settings)
	h.env = {
		clock = function()
			return h.scheduler.now
		end,
		unixMs = function()
			return 1764500000000 + h.scheduler.now
		end,
		random = function()
			return 0.5
		end,
		timer = function(ms, fn)
			h.scheduler:timer(ms, fn)
		end,
		http = function(request, onResponse, onFailure)
			h.backend:http(request, onResponse, onFailure)
		end,
		websocket = h.ws and h.ws:factory() or nil,
		fs = h.fs,
	}
	local options = { jitter = function()
		return 1.0
	end }
	for k, v in pairs(opts.options or {}) do
		options[k] = v
	end
	h.options = options
	h.delivery = C.Delivery.new(h.env, h.game, function()
		return h.settings
	end, options)
	--- A server restart: new service (empty outbox and in-flight set) on the same data folder.
	function h.restart()
		h.delivery:stop()
		h.delivery = C.Delivery.new(h.env, h.game, function()
			return h.settings
		end, options)
		return h.delivery
	end
	function h.advance(ms)
		h.scheduler:advance(ms)
	end
	function h.run()
		h.scheduler:run()
	end
	return h
end

return Fakes
