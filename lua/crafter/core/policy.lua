-- Timings, close codes and the reconnect rules of protocol 3 (backend game-connectors.md sections 9.6, 9.11, 9.12).
-- Port of TransportOptions / CloseCodes / SessionOutcome / ReconnectPolicy from shared/Crafter.Connectors.Core.
-- All durations are milliseconds.
return function(C)
	local P = {}

	P.CLOSE = {
		NORMAL = 1000,
		GOING_AWAY = 1001,
		ABNORMAL = 1006,
		TOO_BIG = 1009,
		SERVER_ERROR = 1011,
		PROTOCOL_ERROR = 4000,
		TOKEN_INVALID = 4001,
		HELLO_TIMEOUT = 4002,
		STORE_UNAVAILABLE = 4003,
		PROTOCOL_UNSUPPORTED = 4004,
		RATE_LIMITED = 4008,
		REPLACED = 4009,
		HEARTBEAT_TIMEOUT = 4010,
		TOO_MANY_SESSIONS = 4013,
		CONFLICT = 4029,
	}
	local CLOSE = P.CLOSE

	--- Protocol defaults; tests shrink them. welcome's heartbeat and limits replace them per session.
	function P.defaultOptions()
		return {
			webSocketUrl = nil, -- nil = built from apiUrl
			connectTimeoutMs = 10000,
			welcomeTimeoutMs = 10000,
			heartbeatIntervalMs = 25000,
			heartbeatTimeoutMs = 75000,
			backoffBaseMs = 1000,
			backoffMaxMs = 60000,
			backoffResetUptimeMs = 60000,
			handshakeFailuresBeforeFallback = 3,
			fallbackProbeIntervalMs = 300000,
			protocolUnsupportedRetryMs = 1800000,
			storeUnavailableDelayMs = 300000,
			rateLimitedDelayMs = 30000,
			replacedDelayMs = 60000,
			tooManySessionsDelayMs = 60000,
			conflictDelayMs = 5000,
			ackBatchDelayMs = 250,
			ackResponseTimeoutMs = 10000,
			longPollWaitSeconds = 25,
			jitter = nil, -- function() -> [0.5, 1.0]; nil = random
		}
	end

	function P.options(overrides)
		local options = P.defaultOptions()
		for k, v in pairs(overrides or {}) do
			options[k] = v
		end
		return options
	end

	-- GWSockets does not hand the close code to Lua; 1.4.0+ passes the close reason text instead. The Crafter backend
	-- closes protocol 3 sockets with fixed machine-readable reasons, so the reason identifies the code.
	local REASONS = {
		hello_timeout = CLOSE.HELLO_TIMEOUT,
		internal_error = CLOSE.SERVER_ERROR,
		server_token_invalid = CLOSE.TOKEN_INVALID,
		store_unavailable = CLOSE.STORE_UNAVAILABLE,
		message_too_big = CLOSE.TOO_BIG,
		hello_required = CLOSE.PROTOCOL_ERROR,
		rate_limited = CLOSE.RATE_LIMITED,
		protocol_unsupported = CLOSE.PROTOCOL_UNSUPPORTED,
		connection_conflict = CLOSE.CONFLICT,
		too_many_sessions = CLOSE.TOO_MANY_SESSIONS,
		heartbeat_timeout = CLOSE.HEARTBEAT_TIMEOUT,
		replaced = CLOSE.REPLACED,
		shutdown = CLOSE.GOING_AWAY,
	}

	--- Close code from what the WebSocket module reported: a number, a known reason text, or nil.
	function P.closeCodeOf(reported)
		if type(reported) == "number" then
			return math.floor(reported)
		end
		if type(reported) ~= "string" then
			return nil
		end
		local text = reported:lower():gsub("^%s+", ""):gsub("%s+$", "")
		if REASONS[text] then
			return REASONS[text]
		end
		local numeric = text:match("^(%d%d%d%d)$") or text:match("^close (%d%d%d%d)") or text:match("code[ :=]+(%d%d%d%d)")
		if numeric then
			return tonumber(numeric)
		end
		if text:find("^connection conflict") then
			return CLOSE.CONFLICT
		end
		if text:find("^server token revoked") or text:find("^invalid server token") then
			return CLOSE.TOKEN_INVALID
		end
		return nil
	end

	-- Session outcome: { welcomed, closeCode, closeReason, uptimeMs, failure } -----------------------------------------

	function P.effectiveCode(outcome)
		return outcome.closeCode or CLOSE.ABNORMAL
	end

	--- A transport-level failure before welcome (refused, timeout, non-101, TLS, proxy). An application close code
	--- (4000-4999) means the WebSocket itself works, so it does not count toward the HTTP fallback.
	function P.isHandshakeFailure(outcome)
		local code = outcome.closeCode
		return not outcome.welcomed and (code == nil or code < 4000 or code > 4999)
	end

	-- Reconnect policy -----------------------------------------------------------------------------------------------

	local Policy = {}
	Policy.__index = Policy

	function P.newPolicy(options, random)
		local self = setmetatable({}, Policy)
		self.options = options
		self.random = random or math.random
		self.attempt = 0
		self.handshakeFailures = 0
		return self
	end

	function Policy:reset()
		self.attempt = 0
		self.handshakeFailures = 0
	end

	function Policy:jitter()
		if self.options.jitter then
			return self.options.jitter()
		end
		return 0.5 + self.random() * 0.5
	end

	--- Backoff before attempt n (n >= 1) without jitter.
	function Policy:baseBackoff(attempt)
		if attempt < 1 then
			attempt = 1
		end
		local options = self.options
		if attempt >= 31 then
			return options.backoffMaxMs
		end
		return math.min(options.backoffMaxMs, options.backoffBaseMs * 2 ^ (attempt - 1))
	end

	--- Returns { action = "reconnect" | "http" | "stop", delayMs, warning }.
	function Policy:decide(outcome)
		local options = self.options
		local code = P.effectiveCode(outcome)
		if code == CLOSE.TOKEN_INVALID then
			return { action = "stop", delayMs = 0 }
		end
		if code == CLOSE.PROTOCOL_UNSUPPORTED then
			self:reset()
			return {
				action = "http",
				delayMs = options.protocolUnsupportedRetryMs,
				warning = "[Crafter] The backend does not support WebSocket protocol 3; using HTTP long-poll and trying again in 30 min.",
			}
		end

		if P.isHandshakeFailure(outcome) then
			self.handshakeFailures = self.handshakeFailures + 1
			if self.handshakeFailures >= options.handshakeFailuresBeforeFallback then
				self:reset()
				return {
					action = "http",
					delayMs = options.fallbackProbeIntervalMs,
					warning = "[Crafter] WebSocket unavailable ("
						.. (outcome.failure or ("close " .. code))
						.. "); using HTTP long-poll and trying the WebSocket again every 5 min.",
				}
			end
		else
			self.handshakeFailures = 0
		end

		if outcome.welcomed and (outcome.uptimeMs or 0) >= options.backoffResetUptimeMs then
			self.attempt = 0
		end
		self.attempt = self.attempt + 1
		local delay = math.floor(self:baseBackoff(self.attempt) * self:jitter())
		local warning
		if code == CLOSE.STORE_UNAVAILABLE then
			-- Fixed: HTTP would fail the same way
			delay = options.storeUnavailableDelayMs
			warning = "[Crafter] The store is unavailable (licence, plan or account state); trying again in 5 min."
		elseif code == CLOSE.RATE_LIMITED then
			delay = math.max(delay, options.rateLimitedDelayMs)
			warning = "[Crafter] Rate limited by the Crafter API; reconnecting in 30 s."
		elseif code == CLOSE.REPLACED then
			delay = math.max(delay, options.replacedDelayMs)
			warning = "[Crafter] Another process connected with the same server token (session replaced). Make sure only one server uses this token."
		elseif code == CLOSE.TOO_MANY_SESSIONS then
			delay = math.max(delay, options.tooManySessionsDelayMs)
			warning = "[Crafter] Too many sessions for this store; reconnecting in 60 s."
		elseif code == CLOSE.CONFLICT then
			delay = math.max(delay, options.conflictDelayMs)
		elseif code == CLOSE.PROTOCOL_ERROR then
			warning = "[Crafter] The backend closed the WebSocket with a protocol error (4000); reconnecting."
		end
		return { action = "reconnect", delayMs = delay, warning = warning }
	end

	C.policy = P
end
