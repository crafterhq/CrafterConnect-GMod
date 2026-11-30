-- Loads the game-independent connector core. load(name) returns the chunk of lua/crafter/core/<name>.lua: include()
-- in Garry's Mod, dofile() in the tests. Every module is a function that adds its part to the shared table C.
local MODULES = { "json", "template", "journal", "settings", "envelope", "policy", "api", "session", "delivery" }

return function(load)
	local C = { VERSION = "1.0.0" }
	for _, name in ipairs(MODULES) do
		local install = load(name)
		if type(install) ~= "function" then
			error("[Crafter] Could not load lua/crafter/core/" .. name .. ".lua")
		end
		install(C)
	end
	return C
end
