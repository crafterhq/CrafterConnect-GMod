local Fakes = require("helpers.fakes")
local P = Fakes.C.policy
local CLOSE = P.CLOSE

local function policy(jitter)
	return P.newPolicy(P.options({ jitter = jitter or function()
		return 1.0
	end }))
end

local function dropped(code, uptimeSeconds)
	return { welcomed = true, closeCode = code, uptimeMs = (uptimeSeconds or 5) * 1000 }
end

local function failedHandshake(code)
	return { welcomed = false, closeCode = code, failure = code == nil and "connect failed: refused" or nil }
end

describe("reconnect policy (sections 9.11, 9.12)", function()
	it("backoff doubles from one second up to sixty", function()
		local p = policy()
		local delays = {}
		for i = 1, 9 do
			delays[i] = p:decide(dropped()).delayMs / 1000
		end
		assert.are.same({ 1, 2, 4, 8, 16, 32, 60, 60, 60 }, delays)
	end)

	it("jitter scales the delay between half and full", function()
		assert.are.equal(500, policy(function()
			return 0.5
		end):decide(dropped()).delayMs)
		local random = P.newPolicy(P.options())
		for _ = 1, 200 do
			local factor = random:jitter()
			assert.is_true(factor >= 0.5 and factor <= 1.0)
		end
	end)

	it("a session that stayed up sixty seconds resets the backoff", function()
		local p = policy()
		for _ = 1, 5 do
			p:decide(dropped())
		end
		assert.are.equal(32000, p:decide(dropped(nil, 59)).delayMs)
		assert.are.equal(1000, p:decide(dropped(nil, 60)).delayMs)
		assert.are.equal(2000, p:decide(dropped()).delayMs)
	end)

	it("three failed handshakes in a row switch to HTTP and probe every five minutes", function()
		local p = policy()
		assert.are.equal("reconnect", p:decide(failedHandshake()).action)
		assert.are.equal("reconnect", p:decide(failedHandshake(CLOSE.ABNORMAL)).action)
		local third = p:decide(failedHandshake())
		assert.are.equal("http", third.action)
		assert.are.equal(300000, third.delayMs)
		assert.truthy(third.warning:find("HTTP long-poll", 1, true))
		assert.are.equal(0, p.handshakeFailures)
	end)

	it("a welcomed session resets the failed handshake count", function()
		local p = policy()
		p:decide(failedHandshake())
		p:decide(failedHandshake())
		p:decide(dropped())
		p:decide(failedHandshake())
		assert.are.equal("reconnect", p:decide(failedHandshake()).action)
		assert.are.equal(2, p.handshakeFailures)
	end)

	for _, code in ipairs({
		CLOSE.STORE_UNAVAILABLE,
		CLOSE.PROTOCOL_ERROR,
		CLOSE.HELLO_TIMEOUT,
		CLOSE.RATE_LIMITED,
		CLOSE.REPLACED,
		CLOSE.TOO_MANY_SESSIONS,
		CLOSE.CONFLICT,
	}) do
		it("application close code " .. code .. " before welcome never triggers the HTTP fallback", function()
			local p = policy()
			for _ = 1, 5 do
				assert.are.equal("reconnect", p:decide(failedHandshake(code)).action)
			end
			assert.are.equal(0, p.handshakeFailures)
		end)
	end

	for _, case in ipairs({
		{ CLOSE.NORMAL, "reconnect", 1 },
		{ CLOSE.GOING_AWAY, "reconnect", 1 },
		{ CLOSE.ABNORMAL, "reconnect", 1 },
		{ CLOSE.TOO_BIG, "reconnect", 1 },
		{ CLOSE.SERVER_ERROR, "reconnect", 1 },
		{ CLOSE.PROTOCOL_ERROR, "reconnect", 1 },
		{ CLOSE.HELLO_TIMEOUT, "reconnect", 1 },
		{ CLOSE.HEARTBEAT_TIMEOUT, "reconnect", 1 },
		{ CLOSE.TOKEN_INVALID, "stop", 0 },
		{ CLOSE.STORE_UNAVAILABLE, "reconnect", 300 },
		{ CLOSE.PROTOCOL_UNSUPPORTED, "http", 1800 },
		{ CLOSE.RATE_LIMITED, "reconnect", 30 },
		{ CLOSE.REPLACED, "reconnect", 60 },
		{ CLOSE.TOO_MANY_SESSIONS, "reconnect", 60 },
		{ CLOSE.CONFLICT, "reconnect", 5 },
	}) do
		it("close " .. case[1] .. " is handled as listed (" .. case[2] .. ", " .. case[3] .. " s)", function()
			local decision = policy():decide(dropped(case[1]))
			assert.are.equal(case[2], decision.action)
			assert.are.equal(case[3] * 1000, decision.delayMs)
		end)
	end

	it("close-code minimums apply on top of a longer backoff", function()
		local p = policy()
		for _ = 1, 6 do
			p:decide(dropped())
		end
		assert.are.equal(60000, p:decide(dropped(CLOSE.CONFLICT)).delayMs)
		assert.are.equal(300000, p:decide(dropped(CLOSE.STORE_UNAVAILABLE)).delayMs)
	end)

	it("replaced sessions log a two-processes warning", function()
		assert.truthy(policy():decide(dropped(CLOSE.REPLACED)).warning:find("same server token", 1, true))
	end)

	it("close 4004 falls back to HTTP even before welcome", function()
		local decision = policy():decide(failedHandshake(CLOSE.PROTOCOL_UNSUPPORTED))
		assert.are.equal("http", decision.action)
		assert.are.equal(1800000, decision.delayMs)
	end)

	it("a missing close frame counts as 1006", function()
		assert.are.equal(CLOSE.ABNORMAL, P.effectiveCode({}))
		assert.is_true(P.isHandshakeFailure({}))
		assert.is_false(P.isHandshakeFailure({ closeCode = CLOSE.STORE_UNAVAILABLE }))
		assert.is_false(P.isHandshakeFailure({ welcomed = true }))
	end)
end)

describe("close code from the WebSocket module (GWSockets reports reasons, not codes)", function()
	for reported, code in pairs({
		server_token_invalid = 4001,
		hello_timeout = 4002,
		store_unavailable = 4003,
		protocol_unsupported = 4004,
		rate_limited = 4008,
		replaced = 4009,
		heartbeat_timeout = 4010,
		too_many_sessions = 4013,
		connection_conflict = 4029,
		["Connection conflict: server already connected"] = 4029,
		hello_required = 4000,
		message_too_big = 1009,
		internal_error = 1011,
		["Server token revoked"] = 4001,
		["  REPLACED "] = 4009,
		["4013"] = 4013,
	}) do
		it("maps " .. string.format("%q", reported) .. " to " .. code, function()
			assert.are.equal(code, P.closeCodeOf(reported))
		end)
	end

	it("passes numeric codes through and knows nothing else", function()
		assert.are.equal(4009, P.closeCodeOf(4009))
		assert.is_nil(P.closeCodeOf(nil))
		assert.is_nil(P.closeCodeOf("No reason specified"))
		assert.is_nil(P.closeCodeOf("Connection refused"))
		assert.is_nil(P.closeCodeOf(""))
	end)
end)
