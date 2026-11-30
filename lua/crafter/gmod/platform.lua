-- Garry's Mod side of the platform layer the core expects (see lua/crafter/core/delivery.lua): timers, HTTP(),
-- GWSockets, the data folder and JSON. Server realm only.
return function(C)
	local env = {}

	--- Runs a callback and reports a Lua error without breaking the caller (timer, HTTP or socket callback).
	local function guard(fn, ...)
		local ok, err = pcall(fn, ...)
		if not ok then
			ErrorNoHalt("[Crafter] Internal error: " .. tostring(err) .. "\n")
		end
	end
	env.guard = guard

	function env.clock()
		return SysTime() * 1000
	end

	function env.unixMs()
		return os.time() * 1000
	end

	env.random = math.random

	function env.timer(ms, fn)
		timer.Simple(ms / 1000, function()
			guard(fn)
		end)
	end

	--- HTTP() is asynchronous; both callbacks run on the main thread.
	function env.http(request, onResponse, onFailure)
		local started = HTTP({
			url = request.url,
			method = request.method,
			headers = request.headers,
			body = request.body,
			type = request.body and "application/json" or nil,
			timeout = math.floor((request.timeoutMs or 45000) / 1000),
			success = function(code, body)
				guard(onResponse, code, body)
			end,
			failed = function(reason)
				guard(onFailure, reason)
			end,
		})
		if started == false then
			timer.Simple(0, function()
				guard(onFailure, "request could not be started")
			end)
		end
	end

	-- GWSockets (https://github.com/FredyH/GWSockets) is a binary module: lua/bin/gmsv_gwsockets_<os>.dll. Without it
	-- env.websocket stays nil and the core runs HTTP long-poll only.
	local installed
	if util.IsBinaryModuleInstalled then
		installed = util.IsBinaryModuleInstalled("gwsockets")
	else
		installed = #(file.Find("lua/bin/gmsv_gwsockets_*", "GAME") or {}) > 0
	end
	env.webSocketInstalled = installed
	if installed and not GWSockets then
		local ok, err = pcall(require, "gwsockets")
		if not ok then
			MsgC(Color(255, 170, 0), "[Crafter] GWSockets is installed but could not be loaded (" .. tostring(err) .. "); using HTTP long-poll.\n")
		end
	end
	env.webSocketModule = GWSockets ~= nil and "GWSockets" or nil

	if GWSockets then
		function env.websocket(url, headers, handlers)
			local socket = GWSockets.createWebSocket(url, true)
			for key, value in pairs(headers) do
				socket:setHeader(key, value)
			end
			function socket:onConnected()
				guard(handlers.onConnected)
			end
			function socket:onMessage(text)
				guard(handlers.onMessage, text)
			end
			function socket:onError(message)
				guard(handlers.onError, message)
			end
			-- GWSockets 1.4+ passes the close reason text, older versions nothing (see C.policy.closeCodeOf)
			function socket:onDisconnected(reason, code)
				guard(handlers.onDisconnected, code or reason)
			end
			return {
				open = function()
					socket:open()
				end,
				write = function(text)
					socket:write(text)
				end,
				close = function()
					socket:close()
				end,
				closeNow = function()
					socket:closeNow()
				end,
			}
		end
	end

	-- Paths are relative to garrysmod/data/
	env.fs = {
		read = function(path)
			return file.Read(path, "DATA")
		end,
		write = function(path, text)
			file.Write(path, text)
			return true
		end,
		delete = function(path)
			if file.Exists(path, "DATA") then
				file.Delete(path)
			end
		end,
		rename = function(from, to)
			if not file.Rename then
				return false
			end
			return file.Rename(from, to, "DATA") ~= false
		end,
		mkdir = function(path)
			if not file.IsDir(path, "DATA") then
				file.CreateDir(path)
			end
		end,
	}

	-- util.JSONToTable decodes in C++; key conversions stay off so ids are never turned into numbers. Encoding keeps the
	-- bundled encoder: util.TableToJSON writes {} as [] and protocol 3 needs objects.
	C.codec.decode = function(text)
		if type(text) ~= "string" then
			return nil
		end
		return util.JSONToTable(text, false, true)
	end

	return env
end
