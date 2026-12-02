-- Texts shown to the admin (console command replies) and to players (chat) in English and Turkish, plus the chat
-- command parser. Plain Lua without Garry's Mod calls, so the busted suite can check it. Logs of the core stay English.
local M = {}

M.LANGUAGES = { "en", "tr" }

M.TEXT = {
	en = {
		console_only = "[Crafter] Run this command on the server console.",
		connect_usage = "[Crafter] Usage: crafter_connect <CODE> (create the code in the Crafter panel under Servers → Connect server).",
		connect_started = "[Crafter] Linking this server...",
		connect_done = "[Crafter] Server linked to the store \"{1}\".",
		connect_error_link_code_invalid = "[Crafter] The link code is wrong or was already used. Create a new one in the Crafter panel.",
		connect_error_link_code_expired = "[Crafter] The link code expired (15 min). Create a new one in the Crafter panel.",
		connect_error_plan_limit_reached = "[Crafter] The store's plan does not allow more servers.",
		connect_error_game_not_supported = "[Crafter] Garry's Mod is not enabled for this store yet.",
		connect_error_plugin_protocol_unsupported = "[Crafter] This connector version is too old. Update it.",
		connect_error_rate_limited = "[Crafter] Too many attempts. Try again in a minute.",
		connect_error_other = "[Crafter] Connect failed ({1}).",
		connect_error_network = "[Crafter] Could not reach the Crafter API ({1}). Check apiUrl and the server's internet connection.",
		status_title = "[Crafter] Connector {1} for Garry's Mod",
		status_linked_yes = "  Linked: yes (token {1})",
		status_linked_no = "  Linked: no (crafter_connect <CODE>)",
		status_transport = "  Transport: {1}",
		status_ws_loaded = "  WebSocket module: GWSockets loaded",
		status_ws_missing = "  WebSocket module: not installed (HTTP long-poll only)",
		status_api = "  API: {1}",
		status_options = "  Online-only: {1}, console: {2}, language: {3}",
		status_queue = "  Unconfirmed acks: {1}, held for offline players: {2}",
		reloaded = "[Crafter] Reloaded data/crafter/config.json.",
		chat_help = "[Crafter] Purchases from the store are delivered to your Steam account. Type !crafter link to see how to link it.",
		chat_link_store = "[Crafter] Sign in with Steam on {1} (or link Steam in your account settings there). Purchases then arrive here automatically.",
		chat_link_nostore = "[Crafter] Sign in with Steam on this server's Crafter store (or link Steam in your account settings there). Purchases then arrive here automatically.",
		chat_link_admin = "[Crafter] Linking the server with the code...",
		chat_link_admin_done = "[Crafter] Server linked to the store \"{1}\".",
		chat_link_admin_failed = "[Crafter] Linking failed, see the server console.",
		chat_not_allowed = "[Crafter] Only a superadmin can link the server.",
	},
	tr = {
		console_only = "[Crafter] Bu komutu sunucu konsolunda çalıştırın.",
		connect_usage = "[Crafter] Kullanım: crafter_connect <KOD> (kodu Crafter panelinde Sunucular → Sunucu bağla altında oluşturun).",
		connect_started = "[Crafter] Sunucu bağlanıyor...",
		connect_done = "[Crafter] Sunucu \"{1}\" mağazasına bağlandı.",
		connect_error_link_code_invalid = "[Crafter] Bağlantı kodu hatalı veya daha önce kullanılmış. Crafter panelinde yeni bir kod oluşturun.",
		connect_error_link_code_expired = "[Crafter] Bağlantı kodunun süresi doldu (15 dk). Crafter panelinde yeni bir kod oluşturun.",
		connect_error_plan_limit_reached = "[Crafter] Mağazanın paketi daha fazla sunucuya izin vermiyor.",
		connect_error_game_not_supported = "[Crafter] Garry's Mod bu mağazada henüz açık değil.",
		connect_error_plugin_protocol_unsupported = "[Crafter] Bu bağlayıcı sürümü çok eski. Güncelleyin.",
		connect_error_rate_limited = "[Crafter] Çok fazla deneme. Bir dakika sonra tekrar deneyin.",
		connect_error_other = "[Crafter] Bağlantı başarısız ({1}).",
		connect_error_network = "[Crafter] Crafter API'ye ulaşılamadı ({1}). apiUrl ayarını ve sunucunun internet bağlantısını kontrol edin.",
		status_title = "[Crafter] Garry's Mod bağlayıcısı {1}",
		status_linked_yes = "  Bağlı: evet (token {1})",
		status_linked_no = "  Bağlı: hayır (crafter_connect <KOD>)",
		status_transport = "  Bağlantı: {1}",
		status_ws_loaded = "  WebSocket modülü: GWSockets yüklü",
		status_ws_missing = "  WebSocket modülü: yüklü değil (yalnızca HTTP long-poll)",
		status_api = "  API: {1}",
		status_options = "  Yalnızca çevrimiçi: {1}, konsol: {2}, dil: {3}",
		status_queue = "  Onay bekleyen: {1}, çevrimdışı oyuncu için bekleyen: {2}",
		reloaded = "[Crafter] data/crafter/config.json yeniden okundu.",
		chat_help = "[Crafter] Mağazadan alınan ürünler Steam hesabınıza teslim edilir. Nasıl bağlayacağınızı görmek için !crafter link yazın.",
		chat_link_store = "[Crafter] {1} adresinde Steam ile giriş yapın (veya oradaki hesap ayarlarınızdan Steam'i bağlayın). Satın aldıklarınız buraya otomatik gelir.",
		chat_link_nostore = "[Crafter] Bu sunucunun Crafter mağazasında Steam ile giriş yapın (veya oradaki hesap ayarlarınızdan Steam'i bağlayın). Satın aldıklarınız buraya otomatik gelir.",
		chat_link_admin = "[Crafter] Sunucu kodla bağlanıyor...",
		chat_link_admin_done = "[Crafter] Sunucu \"{1}\" mağazasına bağlandı.",
		chat_link_admin_failed = "[Crafter] Bağlantı başarısız, sunucu konsoluna bakın.",
		chat_not_allowed = "[Crafter] Sunucuyu yalnızca superadmin bağlayabilir.",
	},
}

--- Text for a key in the language ("en" when the language or the key is missing). {1}, {2}, ... are the arguments.
function M.text(language, key, ...)
	local texts = M.TEXT[language] or M.TEXT.en
	local template = texts[key] or M.TEXT.en[key] or key
	local args = { ... }
	return (template:gsub("{(%d)}", function(index)
		local value = args[tonumber(index)]
		return value ~= nil and tostring(value) or ""
	end))
end

--- Connect error kinds that have their own text.
local CONNECT_ERRORS = {
	link_code_invalid = true,
	link_code_expired = true,
	plan_limit_reached = true,
	game_not_supported = true,
	plugin_protocol_unsupported = true,
	rate_limited = true,
}

--- Text for a failed crafter_connect (err from Delivery:connect).
function M.connectError(language, err)
	if type(err) == "table" and err.kind == "connect_failed" then
		if err.type == "http_429" then
			return M.text(language, "connect_error_rate_limited")
		end
		if CONNECT_ERRORS[err.type] then
			return M.text(language, "connect_error_" .. err.type)
		end
		return M.text(language, "connect_error_other", tostring(err.type))
	end
	local detail = type(err) == "table" and (err.message or err.kind) or err
	return M.text(language, "connect_error_network", tostring(detail))
end

--- Parses a chat line. Returns nil when it is not a Crafter command, else { action = "help" } or
--- { action = "link", code = "<CODE>" | nil }. Accepts !crafter and /crafter, any case.
function M.parseChat(text)
	if type(text) ~= "string" then
		return nil
	end
	local words = {}
	for word in text:gmatch("%S+") do
		words[#words + 1] = word
	end
	local head = words[1] and words[1]:lower()
	if head ~= "!crafter" and head ~= "/crafter" then
		return nil
	end
	local sub = words[2] and words[2]:lower()
	if sub == "link" then
		return { action = "link", code = words[3] }
	end
	return { action = "help" }
end

return M
