local Fakes = require("helpers.fakes")
local Journal = Fakes.C.Journal

describe("executed journal (section 4.5)", function()
	it("creates the directory and starts empty", function()
		local fs = Fakes.memoryFs()
		local journal = Journal.new(fs, "crafter")
		assert.is_true(fs.dirs.crafter)
		assert.is_false(journal:contains("cmd_1"))
		assert.are.equal(0, journal:count())
	end)

	it("remembers ids across restarts", function()
		local fs = Fakes.memoryFs()
		local journal = Journal.new(fs, "crafter")
		journal:add("cmd_1")
		journal:add("cmd_2")
		local again = Journal.new(fs, "crafter")
		assert.is_true(again:contains("cmd_1"))
		assert.is_true(again:contains("cmd_2"))
		assert.is_false(again:contains("cmd_3"))
	end)

	it("ignores duplicates and blank lines", function()
		local fs = Fakes.memoryFs()
		fs.files["crafter/executed-commands.txt"] = "a\n\n  b  \r\na\n"
		local journal = Journal.new(fs, "crafter")
		assert.are.equal(2, journal:count())
		assert.is_true(journal:contains("b"))
		journal:add("a")
		assert.are.equal(2, journal:count())
	end)

	it("keeps only the newest ids up to capacity", function()
		local fs = Fakes.memoryFs()
		local journal = Journal.new(fs, "crafter")
		for i = 1, Journal.CAPACITY + 5 do
			journal.ids["id" .. i] = true
			journal.order[#journal.order + 1] = "id" .. i
		end
		journal:add("last")
		assert.are.equal(Journal.CAPACITY, journal:count())
		assert.is_false(journal:contains("id1"))
		assert.is_false(journal:contains("id6"))
		assert.is_true(journal:contains("id7"))
		assert.is_true(Journal.new(fs, "crafter"):contains("last"))
	end)

	it("trims an oversized file on load", function()
		local fs = Fakes.memoryFs()
		local lines = {}
		for i = 1, Journal.CAPACITY + 10 do
			lines[i] = "id" .. i
		end
		fs.files["crafter/executed-commands.txt"] = table.concat(lines, "\n")
		local journal = Journal.new(fs, "crafter")
		assert.are.equal(Journal.CAPACITY, journal:count())
		assert.is_false(journal:contains("id10"))
		assert.is_true(journal:contains("id11"))
	end)

	it("writes through a temporary file without leaving it behind", function()
		local fs = Fakes.memoryFs()
		local journal = Journal.new(fs, "crafter")
		journal:add("cmd_1")
		assert.is_nil(fs.files["crafter/executed-commands-tmp.txt"])
		assert.are.equal("cmd_1\n", fs.files["crafter/executed-commands.txt"])
	end)

	it("recovers from a crash between delete and rename", function()
		local fs = Fakes.memoryFs()
		fs.files["crafter/executed-commands-tmp.txt"] = "cmd_9\n"
		assert.is_true(Journal.new(fs, "crafter"):contains("cmd_9"))
	end)

	it("writes in place when the platform cannot rename", function()
		local fs = Fakes.memoryFs()
		fs.rename = function()
			return false
		end
		local journal = Journal.new(fs, "crafter")
		journal:add("cmd_1")
		journal:add("cmd_2")
		assert.is_true(Journal.new(fs, "crafter"):contains("cmd_2"))
	end)
end)
