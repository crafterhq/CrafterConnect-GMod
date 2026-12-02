local Fakes = require("helpers.fakes")
local T = Fakes.C.template
local STEAM = Fakes.STEAM

local function steamCommand(template, steamId)
	if steamId == false then
		return { commandId = "cmd_1", command = template }
	end
	steamId = steamId or STEAM
	return { commandId = "cmd_1", command = template, player = steamId, identity = { type = "steam64", value = steamId } }
end

local function render(command, online)
	return T.render(command.command, T.values(command, online))
end

describe("command template (section 5)", function()
	it("fills steamid64 and player_id", function()
		local rendered, failure = render(steamCommand("ulx adduserid {steamid64} vip; say {player_id}"))
		assert.is_nil(failure)
		assert.are.equal("ulx adduserid " .. STEAM .. " vip; say " .. STEAM, rendered)
	end)

	it("leaves unknown tokens and console braces alone", function()
		local rendered, failure = render(steamCommand('give {steamid64} {item} {"a":1} {} {UPPER}'))
		assert.is_nil(failure)
		assert.are.equal("give " .. STEAM .. ' {item} {"a":1} {} {UPPER}', rendered)
	end)

	it("replaces in one pass without rescanning values", function()
		local rendered, failure = render(steamCommand("say {username}"), { steamId64 = STEAM, name = "{steamid64}" })
		assert.is_nil(failure)
		assert.are.equal("say {steamid64}", rendered)
	end)

	it("handles adjacent and doubled braces like the C# core", function()
		local rendered = render(steamCommand("{{player_id}}{player_id}"))
		assert.are.equal("{" .. STEAM .. "}" .. STEAM, rendered)
	end)

	local unsafe = {
		'Bad"Name',
		"Bad'Name",
		"x;quit",
		"back\\slash",
		"line\nbreak",
		"carriage\rreturn",
		"tab\there",
		"nul\0char",
		"del\127char",
		"nel\194\133name", -- U+0085
		"c1\194\128name", -- U+0080
		"c1end\194\159name", -- U+009F
		"ls\226\128\168name", -- U+2028
		"ps\226\128\169name", -- U+2029
	}
	for _, name in ipairs(unsafe) do
		it("rejects the unsafe value " .. string.format("%q", name), function()
			local rendered, failure = render(steamCommand("say {username}"), { steamId64 = STEAM, name = name })
			assert.is_nil(rendered)
			assert.are.equal("unsafe_variable", failure)
		end)
	end

	it("rejects an empty value", function()
		local rendered, failure = render(steamCommand("say {player_name}"), { steamId64 = STEAM, name = "" })
		assert.is_nil(rendered)
		assert.are.equal("unsafe_variable", failure)
	end)

	for _, name in ipairs({ "Alice", "Dr. Ölçer", "名前", "xX_Pro-Gamer_Xx", "a b c", "[TAG] Bob", "Emoji 😀" }) do
		it("accepts the ordinary name " .. name, function()
			local rendered, failure = render(steamCommand("say {player_name}"), { steamId64 = STEAM, name = name })
			assert.is_nil(failure)
			assert.are.equal("say " .. name, rendered)
		end)
	end

	it("a variable without a value on this server is unknown_variable", function()
		local rendered, failure = render(steamCommand("kickid {userid}"))
		assert.is_nil(rendered)
		assert.are.equal("unknown_variable", failure)
	end)

	it("fills {userid} for online players", function()
		local rendered = render(steamCommand("kickid {userid} thanks"), { steamId64 = STEAM, name = "Alice", userId = "12" })
		assert.are.equal("kickid 12 thanks", rendered)
	end)

	it("steamid64 is unknown for non-steam identities", function()
		local command = { commandId = "c", command = "x {steamid64}", player = "alice", identity = { type = "game_account", value = "alice" } }
		local rendered, failure = render(command)
		assert.is_nil(rendered)
		assert.are.equal("unknown_variable", failure)
		assert.are.equal("y alice", render({ commandId = "c", command = "y {player_id}", player = "alice", identity = command.identity }))
	end)

	it("values use the live name when online and the identity otherwise", function()
		local command = steamCommand("x")
		local online = T.values(command, { steamId64 = STEAM, name = "Alice", userId = "3" })
		assert.are.equal(STEAM, online.player_id)
		assert.are.equal("Alice", online.username)
		assert.are.equal("Alice", online.player_name)
		assert.are.equal("3", online.userid)
		local offline = T.values(command, nil)
		assert.are.equal(STEAM, offline.username)
		assert.are.equal(T.NONE, offline.player_name)
		assert.are.equal(T.NONE, offline.userid)
	end)

	it("values fall back to player when identity is missing", function()
		local values = T.values({ commandId = "c", command = "x", player = STEAM }, nil)
		assert.are.equal(STEAM, values.player_id)
		assert.are.equal(T.NONE, values.steamid64)
		assert.are.equal(STEAM, values.username)
		local none = T.values({ commandId = "c", command = "x" }, nil)
		assert.are.equal(T.NONE, none.player_id)
		assert.are.equal(T.NONE, none.username)
	end)

	for value, valid in pairs({
		["76561198000000001"] = true,
		["76561190000000000"] = true,
		["7656119800000000"] = false,
		["765611980000000011"] = false,
		["86561198000000001"] = false,
		["7656119800000000a"] = false,
		[""] = false,
	}) do
		it("validates the SteamID64 " .. (value == "" and "(empty)" or value), function()
			assert.are.equal(valid, T.isValidSteamId64(value))
		end)
	end

	it("rejects non-string SteamID64 values", function()
		assert.is_false(T.isValidSteamId64(nil))
		assert.is_false(T.isValidSteamId64(76561198000000001))
	end)

	it("detects variables that need the player online", function()
		assert.is_true(T.uses("say {player_name}", T.ONLINE_VARIABLES))
		assert.is_true(T.uses("kickid {userid}", T.ONLINE_VARIABLES))
		assert.is_false(T.uses("say {username} {steamid64}", T.ONLINE_VARIABLES))
		assert.is_false(T.uses(nil, T.ONLINE_VARIABLES))
	end)

	it("render with no tokens returns the template", function()
		assert.are.equal("ulx god *", (T.render("ulx god *", {})))
	end)

	it("a non-string command fails instead of throwing", function()
		local rendered, failure = T.render(nil, {})
		assert.is_nil(rendered)
		assert.are.equal("command_failed", failure)
	end)
end)

describe("console input rule (section 9.9)", function()
	it("is one line without control characters", function()
		assert.is_true(T.isSafeConsoleInput("status"))
		assert.is_true(T.isSafeConsoleInput("say hello; status"))
		assert.is_false(T.isSafeConsoleInput("status\nquit"))
		assert.is_false(T.isSafeConsoleInput("status\rquit"))
		assert.is_false(T.isSafeConsoleInput("a\226\128\168b"))
		assert.is_false(T.isSafeConsoleInput("   "))
		assert.is_false(T.isSafeConsoleInput(nil))
	end)

	it("has a 512 character limit counted in characters", function()
		assert.is_true(T.isSafeConsoleInput(string.rep("a", 512)))
		assert.is_false(T.isSafeConsoleInput(string.rep("a", 513)))
		assert.is_true(T.isSafeConsoleInput(string.rep("ç", 512)))
		assert.is_false(T.isSafeConsoleInput(string.rep("ç", 513)))
	end)
end)

describe("legacy SteamID variable {steamid} (#760)", function()
	it("converts a SteamID64 to STEAM_0:Y:Z", function()
		assert.are.equal("STEAM_0:0:11101", T.legacySteamId("76561197960287930"))
		assert.are.equal("STEAM_0:1:19867136", T.legacySteamId(STEAM))
		assert.are.equal("STEAM_0:0:0", T.legacySteamId("76561197960265728"))
	end)

	it("rejects ids that are not a SteamID64 of an individual account", function()
		assert.is_nil(T.legacySteamId("76561197960265727"))
		assert.is_nil(T.legacySteamId("7656119796026572"))
		assert.is_nil(T.legacySteamId(nil))
	end)

	it("is filled offline from the steam64 identity", function()
		local rendered, failure = render(steamCommand("ulx adduserid {steamid} vip"))
		assert.is_nil(failure)
		assert.are.equal("ulx adduserid STEAM_0:1:19867136 vip", rendered)
	end)

	it("is unknown without a steam64 identity", function()
		local rendered, failure = render({ commandId = "cmd_1", command = "say {steamid}", player = "Alex" })
		assert.is_nil(rendered)
		assert.are.equal("unknown_variable", failure)
	end)
end)
