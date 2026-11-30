local Fakes = require("helpers.fakes")
local E = Fakes.C.envelope
local json = Fakes.C.json

describe("protocol 3 envelope (section 9.2)", function()
	it("serializes every field and omits re and name when unset", function()
		local text = E.serialize({ type = "ping", id = "c1", ts = 1764500025000, data = { online = 2 } })
		assert.are.equal('{"data":{"online":2},"id":"c1","ts":1764500025000,"type":"ping","v":3}', text)
		local full = json.decode(E.serialize({ type = "response", id = "c2", ts = 1, re = "s9", name = "x", data = {} }))
		assert.are.equal("s9", full.re)
		assert.are.equal("x", full.name)
	end)

	it("serializes empty data as an object", function()
		assert.truthy(E.serialize({ type = "pong", id = "c1", ts = 1, re = "s1" }):find('"data":{}', 1, true))
	end)

	it("serialize can be called twice", function()
		local message = { type = "ping", id = "c1", ts = 1, data = { online = 1 } }
		assert.are.equal(E.serialize(message), E.serialize(message))
	end)

	it("parses a backend message and ignores unknown fields", function()
		local m = E.parse('{"v":3,"type":"command","id":"s7","ts":1764500001000,"re":null,"extra":true,"data":{"commandId":"cmd_1"}}')
		assert.are.equal(3, m.v)
		assert.are.equal("command", m.type)
		assert.are.equal("s7", m.id)
		assert.are.equal(1764500001000, m.ts)
		assert.is_nil(m.re)
		assert.are.equal("cmd_1", m.data.commandId)
	end)

	it("rejects messages without type and id", function()
		for _, text in ipairs({ "nope", "[]", '{"v":3}', '{"type":"x"}', '{"id":"x"}', '{"type":"","id":"a"}', '{"type":1,"id":"a"}' }) do
			assert.is_nil(E.parse(text))
		end
	end)

	it("missing data reads as an empty table", function()
		assert.are.same({}, E.parse('{"v":3,"type":"pong","id":"s1"}').data)
		assert.are.same({}, E.parse('{"v":3,"type":"pong","id":"s1","data":"x"}').data)
	end)

	it("message ids are unique and valid", function()
		local ids = E.ids()
		local seen = {}
		for _ = 1, 500 do
			local id = ids.next()
			assert.is_nil(seen[id])
			seen[id] = true
			assert.truthy(id:match("^[A-Za-z0-9_.:-]+$"))
			assert.is_true(#id <= 64)
		end
	end)
end)
