-- Command ids this server already ran (backend game-connectors.md section 4.5). A redelivered command found here is
-- acked again without running it. Keeps the newest CAPACITY ids in a text file in the data folder, one per line.
--
-- fs: { read(path) -> text|nil, write(path, text), delete(path), rename(from, to) -> bool, mkdir(path) }
-- In Garry's Mod the paths are relative to garrysmod/data/ (file.Write only allows some extensions, so the
-- temporary file also ends in .txt).
return function(C)
	local Journal = {}
	Journal.__index = Journal
	Journal.CAPACITY = 2000
	Journal.FILE = "executed-commands.txt"
	Journal.TEMP_FILE = "executed-commands-tmp.txt"

	function Journal.new(fs, directory)
		local self = setmetatable({}, Journal)
		self.fs = fs
		self.path = directory .. "/" .. Journal.FILE
		self.temp = directory .. "/" .. Journal.TEMP_FILE
		self.order = {}
		self.ids = {}
		fs.mkdir(directory)
		-- A crash between delete and rename leaves only the temporary file: read it then
		local text = fs.read(self.path) or fs.read(self.temp)
		if text then
			for line in text:gmatch("[^\r\n]+") do
				local id = line:match("^%s*(.-)%s*$")
				if id ~= "" and not self.ids[id] then
					self.ids[id] = true
					self.order[#self.order + 1] = id
				end
			end
			self:trim()
		end
		return self
	end

	function Journal:contains(commandId)
		return self.ids[commandId] == true
	end

	function Journal:count()
		return #self.order
	end

	function Journal:trim()
		local excess = #self.order - Journal.CAPACITY
		if excess <= 0 then
			return
		end
		for i = 1, excess do
			self.ids[self.order[i]] = nil
		end
		local kept = {}
		for i = excess + 1, #self.order do
			kept[#kept + 1] = self.order[i]
		end
		self.order = kept
	end

	--- Records a run. Rewrites the file through a temporary file so a crash never leaves a half-written journal.
	function Journal:add(commandId)
		if self.ids[commandId] then
			return
		end
		self.ids[commandId] = true
		self.order[#self.order + 1] = commandId
		self:trim()
		local fs = self.fs
		fs.write(self.temp, table.concat(self.order, "\n") .. "\n")
		fs.delete(self.path)
		if not fs.rename(self.temp, self.path) then
			-- No rename on this platform: write in place (the temporary copy stays as a fallback)
			fs.write(self.path, table.concat(self.order, "\n") .. "\n")
			return
		end
	end

	C.Journal = Journal
end
