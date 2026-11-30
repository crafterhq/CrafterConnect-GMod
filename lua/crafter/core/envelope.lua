-- The protocol 3 envelope {v, type, id, ts, re, name, data} (backend game-connectors.md section 9.2), message types,
-- capabilities and session message ids. Unknown fields are ignored.
return function(C)
	local E = {}

	E.VERSION = 3

	E.TYPES = {
		hello = "hello",
		welcome = "welcome",
		ping = "ping",
		pong = "pong",
		command = "command",
		ack = "ack",
		event = "event",
		request = "request",
		response = "response",
		error = "error",
	}

	E.CAPABILITIES = {
		players = "players",
		playerOnline = "player_online",
		serverStatus = "server_status",
		console = "console",
	}

	--- Parses one text frame; nil when it is not a valid envelope (not JSON, not an object, no type / id).
	function E.parse(text)
		local obj = C.codec.decode(text)
		if type(obj) ~= "table" then
			return nil
		end
		local kind, id = obj.type, obj.id
		if type(kind) ~= "string" or kind == "" or type(id) ~= "string" or id == "" then
			return nil
		end
		return {
			v = tonumber(obj.v) or 0,
			type = kind,
			id = id,
			ts = tonumber(obj.ts) or 0,
			re = type(obj.re) == "string" and obj.re or nil,
			name = type(obj.name) == "string" and obj.name or nil,
			data = type(obj.data) == "table" and obj.data or {},
		}
	end

	function E.serialize(message)
		return C.json.encode(C.json.object({
			v = E.VERSION,
			type = message.type,
			id = message.id,
			ts = message.ts,
			re = message.re,
			name = message.name,
			data = C.json.object(message.data or {}),
		}))
	end

	--- Message ids unique per session: c1, c2, ...
	function E.ids()
		local n = 0
		return {
			next = function()
				n = n + 1
				return "c" .. n
			end,
		}
	end

	C.envelope = E
end
