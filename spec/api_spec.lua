local Fakes = require("helpers.fakes")
local C = Fakes.C

local function setup(opts)
	local h = Fakes.harness(opts)
	local api = C.Api.new(h.env, function()
		return h.settings
	end, "CrafterConnector/1.0.0 (gmod; gmod)")
	api.webSocketAvailable = (opts or {}).websocket ~= false
	return h, api
end

--- Runs an async API call to completion and returns its callback arguments.
local function call(h, fn)
	local result
	fn(function(...)
		result = { ... }
	end)
	h.advance(30000)
	assert.is_not_nil(result, "the callback never ran")
	return unpack(result)
end

local SERVER = { name = "Main", host = "203.0.113.10", port = 27015, gameVersion = "2024.10.29", maxPlayers = 32 }

describe("HTTP plugin API (section 4)", function()
	it("connect sends the registration body without a token", function()
		local h, api = setup({ token = "" })
		local err, result = call(h, function(cb)
			api:connect("K7QM-4XPD", "gmod", "gmod", "1.0.0", SERVER, cb)
		end)
		assert.is_nil(err)
		assert.are.equal("srv_1", result.serverId)
		assert.are.equal("cct_NewToken987654321", result.serverToken)
		assert.are.equal("Example Store", result.storeName)
		local request = h.backend:requestsTo("/plugin/v2/connect")[1]
		assert.are.equal("POST", request.method)
		assert.are.equal("https://api.example.test/plugin/v2/connect", request.url)
		assert.is_nil(request.headers.Authorization)
		assert.are.equal("application/json", request.headers["Content-Type"])
		assert.are.same({
			code = "K7QM-4XPD",
			game = "gmod",
			platform = "gmod",
			pluginVersion = "1.0.0",
			protocol = 3,
			transport = "ws",
			server = SERVER,
		}, request.body)
	end)

	it("connect with the http transport says http_poll", function()
		local h, api = setup({ transport = "http" })
		call(h, function(cb)
			api:connect("K7QM-4XPD", "gmod", "gmod", "1.0.0", SERVER, cb)
		end)
		assert.are.equal("http_poll", h.backend:requestsTo("/plugin/v2/connect")[1].body.transport)
	end)

	it("connect without the WebSocket module says http_poll", function()
		local h, api = setup({ websocket = false })
		call(h, function(cb)
			api:connect("K7QM-4XPD", "gmod", "gmod", "1.0.0", SERVER, cb)
		end)
		assert.are.equal("http_poll", h.backend:requestsTo("/plugin/v2/connect")[1].body.transport)
	end)

	for code, expected in pairs({ ["WRON-GCOD"] = "link_code_invalid", ["EXPI-RED0"] = "link_code_expired", ["BROK-EN00"] = "http_500", ["NOTO-KEN0"] = "invalid_response" }) do
		it("connect reports " .. expected, function()
			local h, api = setup()
			local err, result = call(h, function(cb)
				api:connect(code, "gmod", "gmod", "1.0.0", SERVER, cb)
			end)
			assert.is_nil(result)
			assert.are.equal("connect_failed", err.kind)
			assert.are.equal(expected, err.type)
		end)
	end

	it("every other call sends the bearer token and user agent", function()
		local h, api = setup()
		call(h, function(cb)
			api:poll(nil, 0, cb)
		end)
		local request = h.backend:requestsTo("/plugin/v2/commands")[1]
		assert.are.equal("Bearer " .. Fakes.TOKEN, request.headers.Authorization)
		assert.are.equal("CrafterConnector/1.0.0 (gmod; gmod)", request.headers["User-Agent"])
		assert.is_nil(request.url:find(Fakes.TOKEN, 1, true))
	end)

	it("poll without a filter omits players", function()
		local h, api = setup()
		call(h, function(cb)
			api:poll(nil, 0, cb)
		end)
		local request = h.backend:requestsTo("/plugin/v2/commands")[1]
		assert.are.equal("https://api.example.test/plugin/v2/commands?limit=50&wait=0", request.url)
	end)

	it("poll wait is clamped to the long-poll range", function()
		local h, api = setup()
		call(h, function(cb)
			api:poll(nil, 99, cb)
		end)
		call(h, function(cb)
			api:poll(nil, -3, cb)
		end)
		local requests = h.backend:requestsTo("/plugin/v2/commands")
		assert.are.equal("25", requests[1].params.wait)
		assert.are.equal("0", requests[2].params.wait)
	end)

	it("poll remembers nextPollMs, capped at one minute", function()
		local h, api = setup()
		h.backend.nextPollMs = 1500
		call(h, function(cb)
			api:poll(nil, 0, cb)
		end)
		assert.are.equal(1500, api.lastNextPollMs)
		h.backend.nextPollMs = 999999
		call(h, function(cb)
			api:poll(nil, 0, cb)
		end)
		assert.are.equal(60000, api.lastNextPollMs)
	end)

	it("poll with nobody online sends an empty players parameter", function()
		local h, api = setup()
		call(h, function(cb)
			api:poll({}, 0, cb)
		end)
		assert.truthy(h.backend:requestsTo("/plugin/v2/commands")[1].url:find("&players=$"))
	end)

	it("poll sends up to 200 escaped identities", function()
		local h, api = setup()
		local ids = {}
		for i = 1, 250 do
			ids[i] = "7656119800000" .. string.format("%04d", i)
		end
		ids[1] = "a b,c"
		call(h, function(cb)
			api:poll(ids, 0, cb)
		end)
		local request = h.backend:requestsTo("/plugin/v2/commands")[1]
		assert.truthy(request.url:find("players=a%20b%2Cc%2C76561198000000002", 1, true))
		local count = 0
		for _ in request.params.players:gmatch(",") do
			count = count + 1
		end
		assert.are.equal(200, count) -- 201 parts: "a b" and "c" from the first id, then 199 more
	end)

	it("poll parses commands from the protocol payload", function()
		local h, api = setup()
		h.backend:enqueue(h.backend:command("cmd_1", "ulx adduserid {steamid64} vip", Fakes.STEAM, { requireOnline = true }))
		local err, commands = call(h, function(cb)
			api:poll(nil, 0, cb)
		end)
		assert.is_nil(err)
		assert.are.equal(1, #commands)
		assert.are.equal("cmd_1", commands[1].commandId)
		assert.are.equal("ulx adduserid {steamid64} vip", commands[1].command)
		assert.are.equal("steam64", commands[1].identity.type)
		assert.are.equal(Fakes.STEAM, commands[1].identity.value)
		assert.is_true(commands[1].requireOnline)
	end)

	it("poll treats a missing list as empty", function()
		local h, api = setup()
		h.backend.http = function(_, _, onResponse)
			h.scheduler:timer(0, function()
				onResponse(200, "{}")
			end)
		end
		local err, commands = call(h, function(cb)
			api:poll(nil, 0, cb)
		end)
		assert.is_nil(err)
		assert.are.same({}, commands)
	end)

	it("unauthorized means the token was revoked", function()
		local h, api = setup({ token = "cct_revoked_0000" })
		local err = call(h, function(cb)
			api:poll(nil, 0, cb)
		end)
		assert.are.equal("revoked", err.kind)
	end)

	it("too many requests is rate limited", function()
		local h, api = setup()
		h.backend.failNext["/plugin/v2/commands"] = { 429 }
		local err = call(h, function(cb)
			api:poll(nil, 0, cb)
		end)
		assert.are.equal("rate_limited", err.kind)
	end)

	it("other failures are HTTP errors without the token", function()
		local h, api = setup()
		h.backend.failNext["/plugin/v2/acks"] = { 503 }
		local err = call(h, function(cb)
			api:sendAcks({ { commandId = "a", status = "executed" } }, {}, cb)
		end)
		assert.are.equal("http", err.kind)
		assert.are.equal(503, err.status)
		assert.is_nil(err.message:find(Fakes.TOKEN, 1, true))
	end)

	it("network failures surface as network errors", function()
		local h, api = setup()
		h.backend.failNext["/plugin/v2/events"] = { "network" }
		local err = call(h, function(cb)
			api:sendEvents({ { event = "heartbeat", data = {} } }, cb)
		end)
		assert.are.equal("network", err.kind)
	end)

	it("acks and nacks use the protocol shape", function()
		local h, api = setup()
		local err = call(h, function(cb)
			api:sendAcks({ { commandId = "a", status = "executed" } }, { { commandId = "b", reason = "unsafe_variable" } }, cb)
		end)
		assert.is_nil(err)
		assert.are.same({
			acks = { { commandId = "a", status = "executed" } },
			nacks = { { commandId = "b", reason = "unsafe_variable" } },
		}, h.backend:requestsTo("/plugin/v2/acks")[1].body)
	end)

	it("nothing to ack sends nothing", function()
		local h, api = setup()
		local err = call(h, function(cb)
			api:sendAcks({}, {}, cb)
		end)
		assert.is_nil(err)
		assert.are.equal(0, #h.backend.requests)
	end)

	it("events use the protocol shape and empty data stays an object", function()
		local h, api = setup()
		local raw
		local original = h.backend.http
		h.backend.http = function(self, request, onResponse, onFailure)
			raw = request.body
			return original(self, request, onResponse, onFailure)
		end
		call(h, function(cb)
			api:sendEvents({ { event = "heartbeat", data = { online = 3, maxPlayers = 32 } }, { event = "x" } }, cb)
		end)
		assert.are.equal('{"events":[{"data":{"maxPlayers":32,"online":3},"event":"heartbeat"},{"data":{},"event":"x"}]}', raw)
	end)
end)
