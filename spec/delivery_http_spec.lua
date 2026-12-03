-- HTTP long-poll transport (sections 4.3-4.5): same scenarios as DeliveryServiceTests in the C# core.
local Fakes = require("helpers.fakes")
local STEAM, STEAM2 = Fakes.STEAM, Fakes.STEAM2

local function http(opts)
	opts = opts or {}
	opts.transport = opts.transport or "http"
	return Fakes.harness(opts)
end

local function eventsNamed(h, name)
	local out = {}
	for _, e in ipairs(h.backend.events) do
		if e.event == name then
			out[#out + 1] = e
		end
	end
	return out
end

local function noTokenInLogs(h)
	assert.is_nil(h.game.allLogs():find(Fakes.TOKEN, 1, true))
	assert.is_nil(h.game.allLogs():find(h.backend.token, 1, true))
end

describe("HTTP long-poll delivery", function()
	it("first cycle says hello with a heartbeat and later cycles do not repeat it", function()
		local h = http()
		h.delivery:start()
		h.advance(100)
		local hello = eventsNamed(h, "hello")
		assert.are.equal(1, #hello)
		assert.are.same({ platform = "gmod", version = "1.0.0", protocol = 2, gameVersion = "2024.10.29", capabilities = {} }, hello[1].data)
		assert.are.equal(1, #eventsNamed(h, "heartbeat"))
		assert.are.same({ online = 0, maxPlayers = 32 }, eventsNamed(h, "heartbeat")[1].data)
		h.advance(25000) -- first long poll ends empty; the next cycle needs no heartbeat yet
		assert.are.equal(1, #eventsNamed(h, "heartbeat"))
		h.advance(25000)
		assert.are.equal(1, #eventsNamed(h, "hello"))
		assert.are.equal(2, #eventsNamed(h, "heartbeat"))
		assert.are.equal("http long-poll (transport: http)", h.delivery:transportStatus())
		noTokenInLogs(h)
	end)

	it("long polls with wait=25 and the online players", function()
		local h = http()
		h.game.join(STEAM, "Alice")
		h.delivery:start()
		h.advance(100)
		local poll = h.backend:requestsTo("/plugin/v2/commands")[1]
		assert.are.equal("25", poll.params.wait)
		assert.are.equal(STEAM, poll.params.players)
	end)

	it("pollWaitSeconds = 0 polls without waiting every pollIntervalSeconds", function()
		local h = http()
		h.settings.pollWaitSeconds = 0
		h.settings.pollIntervalSeconds = 10
		h.game.join(STEAM, "Alice")
		h.delivery:start()
		h.advance(100)
		local polls = h.backend:requestsTo("/plugin/v2/commands")
		assert.are.equal(1, #polls)
		assert.are.equal("0", polls[1].params.wait)
		h.advance(9000)
		assert.are.equal(1, #h.backend:requestsTo("/plugin/v2/commands"))
		h.advance(2000)
		assert.are.equal(2, #h.backend:requestsTo("/plugin/v2/commands"))
		h.backend:enqueue(h.backend:command("cmd_1", "say hi", STEAM))
		h.advance(10000)
		assert.are.equal("executed", h.backend.acked.cmd_1)
	end)

	it("delivers to an online player and acks it", function()
		local h = http()
		h.game.join(STEAM, "Alice")
		h.backend:enqueue(h.backend:command("cmd_1", "ulx adduserid {steamid64} vip", STEAM))
		h.delivery:start()
		h.advance(1000)
		assert.are.same({ "ulx adduserid " .. STEAM .. " vip" }, h.game.executed)
		assert.are.equal("executed", h.backend.acked.cmd_1)
		assert.is_true(h.delivery.journal:contains("cmd_1"))
		assert.are.equal(0, h.delivery:outboxCount())
		assert.truthy(h.game.allLogs():find("Delivered cmd_1.", 1, true))
	end)

	it("runs commands in creation order", function()
		local h = http()
		h.game.join(STEAM, "Alice")
		for i = 1, 3 do
			h.backend:enqueue(h.backend:command("cmd_" .. i, "say " .. i, STEAM))
		end
		h.delivery:start()
		h.advance(1000)
		assert.are.same({ "say 1", "say 2", "say 3" }, h.game.executed)
		assert.are.equal(1, #h.backend.ackCalls)
		assert.are.equal(3, #h.backend.ackCalls[1].acks)
	end)

	it("waits commandDelayMs between commands", function()
		local h = http({ settings = { commandDelayMs = 250 } })
		h.settings.commandDelayMs = 250
		local times = {}
		local execute = h.game.execute
		h.game.execute = function(command)
			times[#times + 1] = h.scheduler.now
			execute(command)
		end
		h.game.join(STEAM, "Alice")
		for i = 1, 3 do
			h.backend:enqueue(h.backend:command("cmd_" .. i, "say " .. i, STEAM))
		end
		h.delivery:start()
		h.advance(2000)
		assert.are.equal(3, #times)
		assert.are.equal(250, times[2] - times[1])
		assert.are.equal(250, times[3] - times[2])
	end)

	it("online-only mode queues purchases until the player joins", function()
		local h = http()
		h.backend:enqueue(h.backend:command("cmd_1", "ulx adduserid {steamid64} vip", STEAM))
		h.delivery:start()
		h.advance(1000)
		assert.are.same({}, h.game.executed)
		assert.are.equal("", h.backend:requestsTo("/plugin/v2/commands")[1].params.players)
		local alice = h.game.join(STEAM, "Alice")
		h.delivery:notifyPlayerJoined(alice)
		h.advance(26000)
		assert.are.same({ "ulx adduserid " .. STEAM .. " vip" }, h.game.executed)
		local join = eventsNamed(h, "player_join")
		assert.are.equal(1, #join)
		assert.are.same({ steamId = STEAM, username = "Alice" }, join[1].data)
		h.game.leave(STEAM)
		h.delivery:notifyPlayerLeft(alice)
		h.advance(26000)
		assert.are.equal(1, #eventsNamed(h, "player_left"))
	end)

	it("offline delivery runs commands for absent players when online-only is off", function()
		local h = http({ onlineOnly = false })
		h.backend:enqueue(h.backend:command("cmd_1", "ulx adduserid {steamid64} vip", STEAM))
		h.delivery:start()
		h.advance(1000)
		assert.is_nil(h.backend:requestsTo("/plugin/v2/commands")[1].params.players)
		assert.are.same({ "ulx adduserid " .. STEAM .. " vip" }, h.game.executed)
		assert.are.equal("executed", h.backend.acked.cmd_1)
	end)

	it("requireOnline is held without an ack and redelivered with the same id", function()
		local h = http({ onlineOnly = false })
		local entry = h.backend:enqueue(h.backend:command("cmd_1", "ulx adduserid {steamid64} vip", STEAM, { requireOnline = true }))
		h.delivery:start()
		h.advance(1000)
		assert.are.same({}, h.game.executed)
		assert.is_nil(h.backend.acked.cmd_1)
		h.advance(80000) -- ack timeout: handed out again
		assert.are.equal(2, entry.attempts)
		assert.are.same({}, h.game.executed)
		h.game.join(STEAM, "Alice")
		h.advance(80000)
		assert.are.same({ "ulx adduserid " .. STEAM .. " vip" }, h.game.executed)
		assert.are.equal("executed", h.backend.acked.cmd_1)
	end)

	it("a player_name variable waits for the player even in offline mode", function()
		local h = http({ onlineOnly = false })
		h.backend:enqueue(h.backend:command("cmd_1", "say thanks {player_name}", STEAM))
		h.delivery:start()
		h.advance(1000)
		assert.are.same({}, h.game.executed)
		assert.is_nil(h.backend.acked.cmd_1)
		assert.is_nil(h.backend.nacked.cmd_1)
	end)

	it("a lost ack is kept and sent before the next poll", function()
		local h = http()
		h.game.join(STEAM, "Alice")
		h.backend.failNext["/plugin/v2/acks"] = { 503 }
		h.backend:enqueue(h.backend:command("cmd_1", "say 1", STEAM))
		h.delivery:start()
		h.advance(1000)
		assert.are.same({ "say 1" }, h.game.executed)
		assert.is_nil(h.backend.acked.cmd_1)
		assert.are.equal(1, h.delivery:outboxCount())
		h.advance(11000)
		assert.are.equal("executed", h.backend.acked.cmd_1)
		assert.are.equal(0, h.delivery:outboxCount())
		-- the retried ack went out before the poll of that cycle
		local order = {}
		for _, r in ipairs(h.backend.requests) do
			if r.path ~= "/plugin/v2/events" then
				order[#order + 1] = r.path
			end
		end
		assert.are.same({ "/plugin/v2/commands", "/plugin/v2/acks", "/plugin/v2/acks", "/plugin/v2/commands" }, order)
		assert.are.same({ "say 1" }, h.game.executed)
	end)

	it("a redelivered command that already ran is acked again but never run twice", function()
		local fs = Fakes.memoryFs()
		fs.files["crafter/executed-commands.txt"] = "cmd_1\n"
		local h = http({ fs = fs })
		h.game.join(STEAM, "Alice")
		h.backend:enqueue(h.backend:command("cmd_1", "say 1", STEAM))
		h.delivery:start()
		h.advance(1000)
		assert.are.same({}, h.game.executed)
		assert.are.equal("executed", h.backend.acked.cmd_1)
	end)

	it("repeated acks are harmless", function()
		local fs = Fakes.memoryFs()
		fs.files["crafter/executed-commands.txt"] = "cmd_1\n"
		local h = http({ fs = fs })
		h.game.join(STEAM, "Alice")
		h.backend:enqueue(h.backend:command("cmd_1", "say 1", STEAM))
		h.delivery:start()
		h.advance(1000)
		h.backend.acked.cmd_1 = nil -- the backend lost it: handed out again after the timeout
		h.advance(80000)
		assert.are.equal(2, h.backend.ackCount.cmd_1)
		assert.are.same({}, h.game.executed)
	end)

	it("an invalid SteamID64 is nacked without running", function()
		local h = http({ onlineOnly = false })
		h.backend:enqueue(h.backend:command("cmd_1", "say {steamid64}", "123"))
		h.delivery:start()
		h.advance(1000)
		assert.are.same({}, h.game.executed)
		assert.are.equal("player_identity_invalid", h.backend.nacked.cmd_1)
	end)

	it("an unsafe name is nacked and the command is not logged", function()
		local h = http()
		h.game.join(STEAM, 'Bad"Name')
		h.backend:enqueue(h.backend:command("cmd_1", "ulx tsay secretword {player_name}", STEAM))
		h.delivery:start()
		h.advance(1000)
		assert.are.same({}, h.game.executed)
		assert.are.equal("unsafe_variable", h.backend.nacked.cmd_1)
		assert.is_nil(h.game.allLogs():find("secretword", 1, true))
		assert.truthy(h.game.allLogs():find("cmd_1 rejected (unsafe_variable)", 1, true))
	end)

	it("a variable this command cannot fill is nacked", function()
		local h = http({ onlineOnly = false })
		h.backend:enqueue({ commandId = "cmd_1", command = "x {steamid64}", player = "alice", identity = { type = "game_account", value = "alice" } })
		h.delivery:start()
		h.advance(1000)
		assert.are.equal("unknown_variable", h.backend.nacked.cmd_1)
	end)

	it("the {userid} variable is filled for online players", function()
		local h = http()
		h.game.join(STEAM, "Alice", "42")
		h.backend:enqueue(h.backend:command("cmd_1", "ulx_kickid {userid}", STEAM))
		h.delivery:start()
		h.advance(1000)
		assert.are.same({ "ulx_kickid 42" }, h.game.executed)
	end)

	it("player-less commands run while nobody is online", function()
		local h = http()
		h.backend:enqueue({ commandId = "cmd_1", command = "say A new supporter!" })
		h.delivery:start()
		h.advance(1000)
		assert.are.same({ "say A new supporter!" }, h.game.executed)
		assert.are.equal("executed", h.backend.acked.cmd_1)
	end)

	it("bridge connector actions are nacked as unsupported", function()
		local h = http()
		h.backend:enqueue({ commandId = "cmd_1", command = "", connector = { id = "conn_1", action = "x" } })
		h.delivery:start()
		h.advance(1000)
		assert.are.equal("connector_unsupported", h.backend.nacked.cmd_1)
		assert.are.same({}, h.game.executed)
	end)

	it("a command the console rejects is nacked as command_failed", function()
		local h = http()
		h.game.join(STEAM, "Alice")
		h.game.failing["broken"] = true
		h.backend:enqueue(h.backend:command("cmd_1", "broken {steamid64}", STEAM))
		h.backend:enqueue(h.backend:command("cmd_2", "say ok", STEAM))
		h.delivery:start()
		h.advance(1000)
		assert.are.equal("command_failed", h.backend.nacked.cmd_1)
		assert.are.equal("executed", h.backend.acked.cmd_2)
		assert.is_nil(h.game.allLogs():find("broken " .. STEAM, 1, true))
	end)

	it("commands without an id are ignored", function()
		local h = http()
		h.backend:enqueue({ command = "say no id" })
		h.backend:enqueue({ commandId = "", command = "say empty id" })
		h.delivery:start()
		h.advance(1000)
		assert.are.same({}, h.game.executed)
		assert.are.equal(0, #h.backend.ackCalls)
	end)

	it("a revoked token stops the loop after one error line", function()
		local h = http({ token = "cct_revoked_0000" })
		h.delivery:start()
		h.advance(1000)
		local count = #h.backend.requests
		h.advance(600000)
		assert.are.equal(count, #h.backend.requests)
		assert.are.equal(1, #h.game.errors)
		assert.truthy(h.game.errors[1]:find("crafter_connect", 1, true))
		assert.is_false(h.delivery:isRunning())
		assert.are.equal("stopped (token revoked)", h.delivery:transportStatus())
	end)

	it("an unreachable API is retried with backoff", function()
		local h = http()
		h.backend.failNext["/plugin/v2/events"] = { "network", "network", "network" }
		h.delivery:start()
		h.advance(1000)
		assert.truthy(h.game.warnings[1]:find("retrying in 10s", 1, true))
		h.advance(10000)
		assert.truthy(h.game.warnings[2]:find("retrying in 10s", 1, true))
		h.advance(10000)
		assert.truthy(h.game.warnings[3]:find("retrying in 20s", 1, true))
		h.advance(20000)
		assert.are.equal(1, #eventsNamed(h, "hello"))
		assert.are.equal(3, #h.game.warnings)
	end)

	it("rate limiting is retried with backoff", function()
		local h = http()
		h.game.join(STEAM, "Alice")
		h.backend.failNext["/plugin/v2/commands"] = { 429 }
		h.backend:enqueue(h.backend:command("cmd_1", "say 1", STEAM))
		h.delivery:start()
		h.advance(1000)
		assert.truthy(h.game.warnings[1]:find("rate_limited", 1, true))
		assert.are.same({}, h.game.executed)
		h.advance(10000)
		assert.are.same({ "say 1" }, h.game.executed)
	end)

	it("start without a token asks for a link and does not call the API", function()
		local h = http({ token = "" })
		h.delivery:start()
		h.advance(60000)
		assert.are.equal(0, #h.backend.requests)
		assert.truthy(h.game.warnings[1]:find("Not linked yet", 1, true))
		assert.is_false(h.delivery:isRunning())
	end)

	it("connect saves the token and starts delivering", function()
		local h = http({ token = "" })
		local result
		h.delivery:connect("  K7QM-4XPD ", function(err, r)
			assert.is_nil(err)
			result = r
		end)
		h.advance(1000)
		assert.are.equal("srv_1", result.serverId)
		assert.are.same({ token = "cct_NewToken987654321", serverId = "srv_1" }, h.game.saved)
		assert.are.equal("K7QM-4XPD", h.backend:requestsTo("/plugin/v2/connect")[1].body.code)
		assert.is_true(h.delivery:isRunning())
		local events = h.backend:requestsTo("/plugin/v2/events")
		assert.are.equal("Bearer cct_NewToken987654321", events[1].headers.Authorization)
		assert.truthy(h.game.allLogs():find('Linked to store "Example Store" (token cct_NewT…)', 1, true))
		noTokenInLogs(h)
	end)

	it("a failed connect keeps the server unlinked", function()
		local h = http({ token = "" })
		local failure
		h.delivery:connect("WRON-GCOD", function(err)
			failure = err
		end)
		h.advance(1000)
		assert.are.equal("link_code_invalid", failure.type)
		assert.is_nil(h.game.saved)
		assert.are.equal("", h.settings.serverToken)
		assert.is_false(h.delivery:isRunning())
	end)

	it("nacks are final and never retried as executions", function()
		local h = http({ onlineOnly = false })
		h.backend:enqueue(h.backend:command("cmd_1", "say {steamid64}", "123"))
		h.delivery:start()
		h.advance(200000)
		assert.are.equal(1, #h.backend.ackCalls)
		assert.are.equal("player_identity_invalid", h.backend.nacked.cmd_1)
		assert.are.same({}, h.game.executed)
	end)

	it("a Lua error in the adapter does not stop the loop", function()
		local h = http()
		local calls = 0
		h.game.onlinePlayers = function()
			calls = calls + 1
			if calls == 1 then
				error("adapter broke")
			end
			return {}
		end
		h.backend:enqueue({ commandId = "cmd_1", command = "say hi" })
		h.delivery:start()
		h.advance(1000)
		assert.are.same({ "say hi" }, h.game.executed)
	end)

	it("without GWSockets the connector uses HTTP long-poll and never probes", function()
		local h = Fakes.harness({ websocket = false })
		h.game.join(STEAM, "Alice")
		h.backend:enqueue(h.backend:command("cmd_1", "say 1", STEAM))
		h.delivery:start()
		h.advance(1000)
		assert.are.equal("http", h.delivery:currentMode())
		assert.are.equal("http long-poll (GWSockets not installed)", h.delivery:transportStatus())
		assert.are.same({ "say 1" }, h.game.executed)
		h.advance(3600000)
		assert.are.equal("http", h.delivery:currentMode())
		assert.truthy(h.game.infos[1]:find("GWSockets not installed", 1, true))
	end)
end)
