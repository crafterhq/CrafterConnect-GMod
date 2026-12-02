local M = dofile("lua/crafter/gmod/messages.lua")

local function placeholders(text)
	local found = {}
	for index in text:gmatch("{(%d)}") do
		found[#found + 1] = index
	end
	table.sort(found)
	return table.concat(found, ",")
end

describe("messages (#760)", function()
	it("has every English key in Turkish with the same placeholders", function()
		for key, en in pairs(M.TEXT.en) do
			local tr = M.TEXT.tr[key]
			assert.is_string(tr, "missing tr text: " .. key)
			assert.are.equal(placeholders(en), placeholders(tr), "placeholders differ: " .. key)
		end
		for key in pairs(M.TEXT.tr) do
			assert.is_string(M.TEXT.en[key], "tr-only key: " .. key)
		end
	end)

	it("fills arguments and falls back to English", function()
		assert.are.equal('[Crafter] Server linked to the store "Demo".', M.text("en", "connect_done", "Demo"))
		assert.are.equal('[Crafter] Sunucu "Demo" mağazasına bağlandı.', M.text("tr", "connect_done", "Demo"))
		assert.are.equal(M.text("en", "reloaded"), M.text("de", "reloaded"))
		assert.are.equal("no_such_key", M.text("en", "no_such_key"))
	end)

	it("does not treat % in an argument as a pattern", function()
		assert.are.equal('[Crafter] Server linked to the store "100% Fun".', M.text("en", "connect_done", "100% Fun"))
	end)

	it("maps connect errors", function()
		local en = M.text("en", "connect_error_link_code_expired")
		assert.are.equal(en, M.connectError("en", { kind = "connect_failed", type = "link_code_expired" }))
		assert.are.equal(
			M.text("tr", "connect_error_rate_limited"),
			M.connectError("tr", { kind = "connect_failed", type = "http_429" })
		)
		assert.are.equal(
			"[Crafter] Connect failed (http_500).",
			M.connectError("en", { kind = "connect_failed", type = "http_500" })
		)
		assert.truthy(M.connectError("en", { kind = "network", message = "timeout" }):find("(timeout)", 1, true))
	end)

	it("parses the chat command", function()
		assert.is_nil(M.parseChat("hello"))
		assert.is_nil(M.parseChat("!crafterx"))
		assert.is_nil(M.parseChat(nil))
		assert.are.same({ action = "help" }, M.parseChat("!crafter"))
		assert.are.same({ action = "help" }, M.parseChat("/Crafter help"))
		assert.are.same({ action = "link" }, M.parseChat("!crafter link"))
		assert.are.same({ action = "link", code = "K7QM-4XPD" }, M.parseChat("  !CRAFTER LINK K7QM-4XPD "))
	end)
end)
