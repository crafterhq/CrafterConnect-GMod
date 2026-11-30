-- JSON for the connector core (Lua 5.1 / LuaJIT, no dependencies).
--
-- The core only talks to C.json.encode / C.json.decode. In Garry's Mod the platform layer swaps decode for
-- util.JSONToTable (C++, with key conversions off); encode always uses this file because util.TableToJSON writes an
-- empty table as [] while protocol 3 needs objects ("data": {}). Tests run everything through this file.
return function(C)
	local json = {}

	local ARRAY = { __crafter_json = "array" }
	local OBJECT = { __crafter_json = "object" }

	--- Marks a table as a JSON array (needed for empty arrays).
	function json.array(t)
		return setmetatable(t or {}, ARRAY)
	end

	--- Marks a table as a JSON object (empty tables are objects anyway).
	function json.object(t)
		return setmetatable(t or {}, OBJECT)
	end

	function json.isArray(t)
		return getmetatable(t) == ARRAY
	end

	local escapes = {
		['"'] = '\\"',
		["\\"] = "\\\\",
		["\b"] = "\\b",
		["\f"] = "\\f",
		["\n"] = "\\n",
		["\r"] = "\\r",
		["\t"] = "\\t",
	}

	local function encodeString(s)
		return '"' .. s:gsub('[%c"\\]', function(c)
			return escapes[c] or string.format("\\u%04x", c:byte())
		end) .. '"'
	end

	local function encodeNumber(n)
		if n ~= n or n == math.huge or n == -math.huge then
			return "null"
		end
		-- %.0f is safe for large integers (unix milliseconds) on every platform, %d is not on 32-bit Windows
		if n == math.floor(n) and n > -9007199254740992 and n < 9007199254740992 then
			return string.format("%.0f", n)
		end
		return string.format("%.14g", n)
	end

	local function isSequence(t)
		local count = 0
		for k in pairs(t) do
			if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
				return false
			end
			count = count + 1
		end
		return count > 0 and count == #t
	end

	local encodeValue

	local function encodeTable(t, seen)
		if seen[t] then
			error("json: circular table")
		end
		seen[t] = true
		local parts = {}
		local mt = getmetatable(t)
		if mt == ARRAY or (mt ~= OBJECT and isSequence(t)) then
			for i = 1, #t do
				parts[i] = encodeValue(t[i], seen)
			end
			seen[t] = nil
			return "[" .. table.concat(parts, ",") .. "]"
		end
		local keys = {}
		for k in pairs(t) do
			keys[#keys + 1] = tostring(k)
		end
		table.sort(keys)
		for _, key in ipairs(keys) do
			local value = t[key]
			if value == nil then
				value = t[tonumber(key)]
			end
			if type(value) ~= "function" then
				parts[#parts + 1] = encodeString(key) .. ":" .. encodeValue(value, seen)
			end
		end
		seen[t] = nil
		return "{" .. table.concat(parts, ",") .. "}"
	end

	encodeValue = function(v, seen)
		local kind = type(v)
		if v == nil or v == json.null then
			return "null"
		elseif kind == "boolean" then
			return v and "true" or "false"
		elseif kind == "number" then
			return encodeNumber(v)
		elseif kind == "string" then
			return encodeString(v)
		elseif kind == "table" then
			return encodeTable(v, seen)
		end
		error("json: cannot encode a " .. kind)
	end

	json.null = setmetatable({}, {
		__tostring = function()
			return "null"
		end,
	})

	function json.encode(value)
		return encodeValue(value, {})
	end

	-- Decoder -------------------------------------------------------------------------------------------------------

	local function utf8(code)
		if code < 0x80 then
			return string.char(code)
		elseif code < 0x800 then
			return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
		elseif code < 0x10000 then
			return string.char(
				0xE0 + math.floor(code / 0x1000),
				0x80 + math.floor(code / 0x40) % 0x40,
				0x80 + code % 0x40
			)
		end
		return string.char(
			0xF0 + math.floor(code / 0x40000),
			0x80 + math.floor(code / 0x1000) % 0x40,
			0x80 + math.floor(code / 0x40) % 0x40,
			0x80 + code % 0x40
		)
	end

	local decodeValue

	local function skip(text, pos)
		local _, last = text:find("^[ \t\r\n]*", pos)
		return last + 1
	end

	local function decodeString(text, pos)
		-- pos is at the opening quote
		local out = {}
		local i = pos + 1
		while true do
			local c = text:sub(i, i)
			if c == "" then
				error("json: unterminated string")
			elseif c == '"' then
				return table.concat(out), i + 1
			elseif c == "\\" then
				local e = text:sub(i + 1, i + 1)
				if e == "u" then
					local hex = text:sub(i + 2, i + 5)
					if not hex:match("^%x%x%x%x$") then
						error("json: bad unicode escape")
					end
					local code = tonumber(hex, 16)
					i = i + 6
					if code >= 0xD800 and code <= 0xDBFF and text:sub(i, i + 1) == "\\u" then
						local low = tonumber(text:sub(i + 2, i + 5), 16)
						if low and low >= 0xDC00 and low <= 0xDFFF then
							code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
							i = i + 6
						end
					end
					out[#out + 1] = utf8(code)
				else
					local map = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
					local value = map[e]
					if not value then
						error("json: bad escape")
					end
					out[#out + 1] = value
					i = i + 2
				end
			else
				local j = text:find('["\\]', i)
				if not j then
					error("json: unterminated string")
				end
				out[#out + 1] = text:sub(i, j - 1)
				i = j
			end
		end
	end

	decodeValue = function(text, pos, depth)
		if depth > 64 then
			error("json: nested too deep")
		end
		pos = skip(text, pos)
		local c = text:sub(pos, pos)
		if c == "{" then
			local obj = {}
			pos = skip(text, pos + 1)
			if text:sub(pos, pos) == "}" then
				return obj, pos + 1
			end
			while true do
				pos = skip(text, pos)
				if text:sub(pos, pos) ~= '"' then
					error("json: expected a key")
				end
				local key
				key, pos = decodeString(text, pos)
				pos = skip(text, pos)
				if text:sub(pos, pos) ~= ":" then
					error("json: expected ':'")
				end
				local value
				value, pos = decodeValue(text, pos + 1, depth + 1)
				obj[key] = value
				pos = skip(text, pos)
				local d = text:sub(pos, pos)
				if d == "}" then
					return obj, pos + 1
				elseif d ~= "," then
					error("json: expected ',' or '}'")
				end
				pos = pos + 1
			end
		elseif c == "[" then
			local arr = json.array({})
			local n = 0
			pos = skip(text, pos + 1)
			if text:sub(pos, pos) == "]" then
				return arr, pos + 1
			end
			while true do
				local value
				value, pos = decodeValue(text, pos, depth + 1)
				n = n + 1
				arr[n] = value
				pos = skip(text, pos)
				local d = text:sub(pos, pos)
				if d == "]" then
					return arr, pos + 1
				elseif d ~= "," then
					error("json: expected ',' or ']'")
				end
				pos = pos + 1
			end
		elseif c == '"' then
			return decodeString(text, pos)
		elseif text:sub(pos, pos + 3) == "true" then
			return true, pos + 4
		elseif text:sub(pos, pos + 4) == "false" then
			return false, pos + 5
		elseif text:sub(pos, pos + 3) == "null" then
			return nil, pos + 4
		end
		local number = text:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
		if number and number ~= "" and number ~= "-" then
			local value = tonumber(number)
			if value then
				return value, pos + #number
			end
		end
		error("json: unexpected character at " .. pos)
	end

	--- Parses JSON text. Returns the value, or nil plus an error message. JSON null reads as nil.
	function json.decode(text)
		if type(text) ~= "string" then
			return nil, "json: not a string"
		end
		local ok, value, pos = pcall(decodeValue, text, 1, 0)
		if not ok then
			return nil, value
		end
		if skip(text, pos) <= #text then
			return nil, "json: trailing characters"
		end
		return value
	end

	C.json = json
	-- The codec the core uses; the platform may replace decode (see the top of this file)
	C.codec = { encode = json.encode, decode = json.decode }
end
