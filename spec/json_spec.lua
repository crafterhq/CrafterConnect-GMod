local Fakes = require("helpers.fakes")
local json = Fakes.C.json

describe("bundled JSON", function()
	it("encodes objects with sorted keys and arrays in order", function()
		assert.are.equal('{"a":1,"b":[1,2,3],"c":"x"}', json.encode({ c = "x", a = 1, b = { 1, 2, 3 } }))
	end)

	it("keeps empty objects and marked empty arrays apart", function()
		assert.are.equal("{}", json.encode({}))
		assert.are.equal("[]", json.encode(json.array({})))
		assert.are.equal('{"data":{},"list":[]}', json.encode({ data = json.object({}), list = json.array({}) }))
	end)

	it("writes large integers without exponent or decimals (unix milliseconds)", function()
		assert.are.equal("1764500000000", json.encode(1764500000000))
		assert.are.equal("-5", json.encode(-5))
		assert.are.equal("30.5", json.encode(30.5))
	end)

	it("escapes quotes, backslashes and control characters", function()
		assert.are.equal('"a\\"b\\\\c\\nd\\u0001"', json.encode('a"b\\c\nd\1'))
	end)

	it("keeps UTF-8 text as it is", function()
		assert.are.equal('"Çınar"', json.encode("Çınar"))
	end)

	it("decodes nested values and keeps SteamID64 strings as strings", function()
		local value = json.decode('{"commandId":"cmd_1","identity":{"type":"steam64","value":"76561198000000001"},"n":12,"ok":true,"list":[1,"a"]}')
		assert.are.equal("cmd_1", value.commandId)
		assert.are.equal("76561198000000001", value.identity.value)
		assert.are.equal(12, value.n)
		assert.is_true(value.ok)
		assert.are.same({ 1, "a" }, { value.list[1], value.list[2] })
	end)

	it("decodes unicode escapes including surrogate pairs", function()
		assert.are.equal("é😀", json.decode('"\\u00e9\\ud83d\\ude00"'))
	end)

	it("reads null as nil and drops the key", function()
		local value = json.decode('{"re":null,"data":{}}')
		assert.is_nil(value.re)
		assert.are.same({}, value.data)
	end)

	it("rejects invalid JSON without throwing", function()
		for _, text in ipairs({ "", "{", "{\"a\":}", "[1,]", "nope", "{} x", 42 }) do
			local value, err = json.decode(text)
			assert.is_nil(value)
			assert.is_string(err)
		end
	end)

	it("round-trips an envelope", function()
		local text = json.encode({ v = 3, type = "ping", id = "c1", ts = 1764500025000, data = { online = 12, maxPlayers = 200 } })
		local back = json.decode(text)
		assert.are.equal(1764500025000, back.ts)
		assert.are.equal(12, back.data.online)
	end)
end)
