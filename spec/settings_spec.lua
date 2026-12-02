local Fakes = require("helpers.fakes")
local S = Fakes.C.settings

describe("connector settings (section 6)", function()
	for input, expected in pairs({
		["https://api.crafter.net.tr/"] = "https://api.crafter.net.tr",
		["  https://api.example.test//  "] = "https://api.example.test",
		[""] = "https://api.crafter.net.tr",
		["   "] = "https://api.crafter.net.tr",
		["http://localhost:3000"] = "http://localhost:3000",
	}) do
		it("normalizes the API URL " .. string.format("%q", input), function()
			assert.are.equal(expected, S.normalizedApiUrl({ apiUrl = input }))
		end)
	end

	it("uses the default API URL when the key is missing", function()
		assert.are.equal(S.DEFAULT_API_URL, S.normalizedApiUrl({}))
	end)

	for value, expected in pairs({ [0] = 5, [4] = 5, [5] = 5, [10] = 10, [60] = 60 }) do
		it("poll interval " .. value .. " becomes " .. expected, function()
			assert.are.equal(expected, S.effectivePollSeconds({ pollIntervalSeconds = value }))
		end)
	end

	for value, expected in pairs({ [-1] = 0, [0] = 0, [250] = 250 }) do
		it("command delay " .. value .. " becomes " .. expected, function()
			assert.are.equal(expected, S.effectiveCommandDelayMs({ commandDelayMs = value }))
		end)
	end

	for api, expected in pairs({
		["https://api.crafter.net.tr"] = "wss://api.crafter.net.tr/website/plugin/wss?protocol=3",
		["HTTPS://api.example.test/"] = "wss://api.example.test/website/plugin/wss?protocol=3",
		["http://localhost:3000"] = "ws://localhost:3000/website/plugin/wss?protocol=3",
	}) do
		it("builds the WebSocket URL from " .. api, function()
			assert.are.equal(expected, S.webSocketUrl({ apiUrl = api }))
		end)
	end

	for transport, expected in pairs({ auto = true, http = false, HTTP = false, [" http "] = false, [""] = true, ws = true }) do
		it("transport " .. string.format("%q", transport) .. (expected and " keeps" or " turns off") .. " the WebSocket", function()
			assert.are.equal(expected, S.useWebSocket({ transport = transport }))
		end)
	end

	it("defaults match the protocol", function()
		local d = S.defaults()
		assert.are.equal("https://api.crafter.net.tr", d.apiUrl)
		assert.are.equal("", d.serverToken)
		assert.are.equal(10, d.pollIntervalSeconds)
		assert.is_true(d.onlineOnly)
		assert.are.equal(250, d.commandDelayMs)
		assert.is_false(d.debug)
		assert.are.equal("auto", d.transport)
		assert.is_false(d.console)
		assert.is_true(d.keepAwake)
		assert.are.equal("en", d.language)
		assert.are.equal("", d.storeUrl)
	end)

	it("message language is tr or en", function()
		assert.are.equal("tr", S.language({ language = " TR " }))
		assert.are.equal("en", S.language({ language = "en" }))
		assert.are.equal("en", S.language({ language = "de" }))
		assert.are.equal("en", S.language({}))
	end)

	it("a pasted token wins over the saved one", function()
		assert.are.equal("cct_pasted", S.resolveToken("  cct_pasted ", "cct_saved"))
		assert.are.equal("cct_saved", S.resolveToken("", "cct_saved"))
		assert.are.equal("cct_saved", S.resolveToken("   ", "cct_saved"))
		assert.are.equal("", S.resolveToken(nil, nil))
	end)

	it("only the first eight token characters are shown", function()
		assert.are.equal("cct_Ab12…", S.tokenPrefix(Fakes.TOKEN))
		assert.are.equal("(none)", S.tokenPrefix(""))
		assert.are.equal("(none)", S.tokenPrefix(nil))
		assert.are.equal("cct…", S.tokenPrefix("cct"))
	end)

	it("HTTP backoff starts at five seconds, doubles and caps at five minutes", function()
		local delays, current = {}, 0
		for i = 1, 9 do
			current = S.nextBackoff(current)
			delays[i] = current / 1000
		end
		assert.are.same({ 5, 10, 20, 40, 80, 160, 300, 300, 300 }, delays)
	end)
end)

describe("connector files", function()
	local warnings
	local function warn(message)
		warnings[#warnings + 1] = message
	end
	before_each(function()
		warnings = {}
	end)

	it("creates config.json with the defaults on first start", function()
		local fs = Fakes.memoryFs()
		local config = S.loadConfig(fs, "crafter", warn)
		assert.are.same(S.defaults(), config)
		local written = Fakes.C.json.decode(fs.files["crafter/config.json"])
		assert.are.equal("https://api.crafter.net.tr", written.apiUrl)
		assert.are.equal(10, written.pollIntervalSeconds)
		assert.is_false(written.console)
	end)

	it("reads the admin's values and ignores wrong types", function()
		local fs = Fakes.memoryFs()
		fs.files["crafter/config.json"] = '{"apiUrl":"https://dev.example.test","onlineOnly":false,"pollIntervalSeconds":"7","console":true,"language":"tr","storeUrl":"https://store.example.test","unknown":1}'
		local config = S.loadConfig(fs, "crafter", warn)
		assert.are.equal("tr", config.language)
		assert.are.equal("https://store.example.test", config.storeUrl)
		assert.are.equal("https://dev.example.test", config.apiUrl)
		assert.is_false(config.onlineOnly)
		assert.are.equal(10, config.pollIntervalSeconds)
		assert.is_true(config.console)
	end)

	it("leaves a broken config.json alone and uses the defaults with a warning", function()
		local fs = Fakes.memoryFs()
		fs.files["crafter/config.json"] = "{ broken"
		local config = S.loadConfig(fs, "crafter", warn)
		assert.are.same(S.defaults(), config)
		assert.are.equal("{ broken", fs.files["crafter/config.json"])
		assert.are.equal(1, #warnings)
	end)

	it("saves and loads state.json; a broken one means not linked", function()
		local fs = Fakes.memoryFs()
		assert.are.same({}, S.loadState(fs, "crafter", warn))
		S.saveState(fs, "crafter", { serverId = "srv_1", serverToken = Fakes.TOKEN })
		assert.are.same({ serverId = "srv_1", serverToken = Fakes.TOKEN }, S.loadState(fs, "crafter", warn))
		fs.files["crafter/state.json"] = "nope"
		assert.are.same({}, S.loadState(fs, "crafter", warn))
		assert.are.equal(1, #warnings)
		assert.is_nil(warnings[1]:find(Fakes.TOKEN, 1, true))
	end)
end)
