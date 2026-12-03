-- Network Diagnostics: observe-only logging, snapshots and the stuck-join watchdog.
-- Loaded (once per Lua state) by every other script in this mod.

if _G.NetDiag then
	return
end

NetDiag = {}
NetDiag._path = ModPath
NetDiag._log_dir = ModPath .. "logs/"

-- The watchdog runs once per TICK_INTERVAL, never per frame.
NetDiag.TICK_INTERVAL = 1
NetDiag.QOS_INTERVAL = 5
NetDiag.QOS_SAMPLES = 24
NetDiag.QUIET_RING_SIZE = 300
NetDiag.KEEP_LOGS = 20
-- Observe-only: the mod never sends, blocks or changes anything in the game.
-- Chat notices are local only, but off by default so nothing shows in game.
NetDiag.NOTIFY_IN_CHAT = false
-- Host: a joiner not spawned after this many seconds gets diagnosed in the log.
NetDiag.HOST_JOIN_STUCK = 30
-- A frame longer than this (seconds between two updates) goes in the timeline, to line stutters up with joins.
NetDiag.HITCH_SECONDS = 0.1

-- Stuck thresholds, in seconds.
NetDiag.JOIN_PENDING = 12 -- vanilla gives up with FAILED_CONNECT at 20
NetDiag.OUTFIT_CONFIRM = 15 -- host asked if our outfits are loaded and we have not answered
NetDiag.OUTFIT_LOADING = 20 -- a peer's outfit assets are still streaming
NetDiag.HOST_SILENT = 4 -- nothing received from the host
NetDiag.TICKET_SLOW = 5 -- host: joiner's login ticket not back yet
NetDiag.WAITING_STATE = 60 -- still in a waiting game state

-- Connection RPCs to trace, both received (ConnectionNetworkHandler) and sent (NetworkPeer:send).
-- true = background traffic: kept in memory and written only with an incident.
NetDiag.RPC = {
	request_join = false,
	auth_request_reply = false,
	request_join_auth = false,
	join_request_reply_auth_chunk = true,
	join_request_auth_chunk = true,
	join_request_reply = false,
	peer_handshake = false,
	peer_exchange_info = false,
	connection_established = false,
	mutual_connection = false,
	kick_peer = false,
	remove_peer_confirmation = false,
	set_loading_state = false,
	set_peer_synched = false,
	set_dropin = false,
	set_waiting = false,
	kick_to_briefing = false,
	spawn_dropin_penalty = false,
	ok_to_load_level = false,
	ok_to_load_lobby = false,
	set_peer_left = false,
	set_menu_sync_state_index = false,
	enter_ingame_lobby_menu = false,
	entered_lobby_confirmation = false,
	set_peer_entered_lobby = false,
	sync_game_settings = false,
	sync_stage_settings = false,
	sync_on_retry_job_stage = false,
	lobby_info = false,
	request_spawn_member = false,
	request_drop_in_pause = false,
	drop_in_pause_confirmation = false,
	report_dead_connection = false,
	set_member_ready = false,
	sync_outfit = false,
	re_open_lobby_request = false,
	re_open_lobby_reply = false,
	sanity_check_network_status = true,
	sanity_check_network_status_reply = true,
	dropin_progress = true,
	send_chat_message = true,
	sync_profile = true,
	sync_player_installed_mod = true,
	sync_is_vr = true
}

NetDiag.FAIL_STATES = {
	server_left = true,
	disconnected = true,
	kicked = true
}

NetDiag.WAITING_STATES = {
	ingame_waiting_for_players = true,
	ingame_waiting_for_spawn_allowed = true
}

NetDiag.KICK_MESSAGES = {
	[0] = "kicked",
	[1] = "removed_dead (timed out)",
	[2] = "auth_fail",
	[3] = "auth_host_fail",
	[4] = "cheated_host",
	[6] = "banned"
}

-- Survives the Lua reload between menu and heist, so one log file covers a whole game launch.
Global.netdiag = Global.netdiag or {
	quiet = {},
	quiet_seq = 0,
	dumped_seq = 0,
	qos = {},
	last_seen = {},
	counts = {},
	fired = {}
}
local G = Global.netdiag

NetDiag._wrapped = setmetatable({}, { __mode = "k" })
NetDiag._tickets = setmetatable({}, { __mode = "k" }) -- peer -> pending login ticket
NetDiag._errors = {}
NetDiag._acc = 0
NetDiag._qos_acc = 0

local function now()
	return os.time()
end

local function stamp()
	return os.date("%H:%M:%S")
end

-- Calls obj:method(...) and swallows any error. For snapshots and the watchdog only.
local function try(obj, method, ...)
	if obj == nil then
		return nil
	end
	local ok, a, b = pcall(function(...)
		return obj[method](obj, ...)
	end, ...)
	if ok then
		return a, b
	end
	-- Always one value: tostring() and friends error on an empty return.
	return nil
end
NetDiag.try = try

local function session()
	return managers.network and try(managers.network, "session")
end

local function fmt(v, max)
	local t = type(v)
	if t == "string" then
		max = max or 48
		if #v > max then
			v = v:sub(1, max) .. "..(" .. #v .. ")"
		end
		return '"' .. v:gsub("[\r\n]", " ") .. '"'
	elseif t == "number" or t == "boolean" or t == "nil" then
		return tostring(v)
	end
	return t
end

local function fmt_table(t)
	if type(t) ~= "table" then
		return tostring(t)
	end
	local parts = {}
	for k, v in pairs(t) do
		parts[#parts + 1] = tostring(k) .. "=" .. fmt(v, 24)
	end
	table.sort(parts)
	return "{" .. table.concat(parts, " ") .. "}"
end

local function yn(v)
	return v and "Y" or "n"
end

-- Output ---------------------------------------------------------------------

function NetDiag:init_log()
	if G.file then
		return
	end

	if file and file.DirectoryExists and not file.DirectoryExists(self._log_dir) and file.CreateDirectory then
		pcall(file.CreateDirectory, self._log_dir)
	end

	G.file = self._log_dir .. os.date("%Y-%m-%d_%H-%M-%S") .. ".log"
	self:write("Network Diagnostics log, game started " .. os.date("%Y-%m-%d %H:%M:%S"))
	self:prune_logs()
end

function NetDiag:prune_logs()
	if not (file and file.GetFiles) then
		return
	end
	local ok, files = pcall(file.GetFiles, self._log_dir)
	if not ok or type(files) ~= "table" then
		return
	end
	local logs = {}
	for _, name in pairs(files) do
		if type(name) == "string" and name:match("%.log$") then
			logs[#logs + 1] = name
		end
	end
	table.sort(logs)
	for i = 1, #logs - self.KEEP_LOGS do
		os.remove(self._log_dir .. logs[i])
	end
end

function NetDiag:write(text)
	local f = G.file and io.open(G.file, "a")
	if f then
		f:write(text, "\n")
		f:close()
	end
end

-- Timeline entry. Quiet entries only go to the in-memory ring, dumped with the next incident.
function NetDiag:log(msg, quiet)
	local line = stamp() .. "  " .. msg
	if quiet then
		G.quiet_seq = G.quiet_seq + 1
		G.quiet[(G.quiet_seq - 1) % self.QUIET_RING_SIZE + 1] = line
	else
		self:write(line)
	end
end

function NetDiag:internal_error(where, err)
	if self._errors[where] then
		return
	end
	self._errors[where] = true
	self:write(stamp() .. "  [internal error in " .. tostring(where) .. "] " .. tostring(err))
end

function NetDiag:stack()
	if not (debug and debug.traceback) then
		return ""
	end
	local out = {}
	for l in debug.traceback("", 3):gmatch("[^\n]+") do
		if not l:find("stack traceback", 1, true) and not l:find("Network Diagnostics", 1, true) then
			out[#out + 1] = "            " .. l:gsub("^%s+", "")
			if #out >= 6 then
				break
			end
		end
	end
	return #out > 0 and ("\n" .. table.concat(out, "\n")) or ""
end

function NetDiag:notify(text)
	if not self.NOTIFY_IN_CHAT or not managers.chat then
		return
	end
	pcall(function()
		managers.chat:_receive_message(ChatManager.GAME or 1, "NetDiag", text, Color(1, 0.3, 0.6, 0.9))
	end)
end

-- Hooking --------------------------------------------------------------------

-- Runs pre(...) before cls[name]. Errors in pre are logged, never raised.
-- Game files redefine their functions when re-required, so a function is only wrapped once.
function NetDiag:wrap(cls, name, pre)
	local orig = cls and cls[name]
	if type(orig) ~= "function" or self._wrapped[orig] then
		return
	end
	local function wrapper(...)
		local ok, err = pcall(pre, ...)
		if not ok then
			self:internal_error(name, err)
		end
		return orig(...)
	end
	self._wrapped[wrapper] = true
	cls[name] = wrapper
end

-- Replaces cls[name] with make(orig). For hooks that need to change arguments.
function NetDiag:replace(cls, name, make)
	local orig = cls and cls[name]
	if type(orig) ~= "function" or self._wrapped[orig] then
		return
	end
	local wrapper = make(orig)
	self._wrapped[wrapper] = true
	cls[name] = wrapper
end

-- Peers ----------------------------------------------------------------------

function NetDiag:peer_label(peer)
	if not peer then
		return "?"
	end
	return tostring(try(peer, "id") or "?") .. ":" .. tostring(try(peer, "name") or "?")
end

function NetDiag:peer_from_rpc(rpc)
	local s = session()
	local ip = s and try(rpc, "ip_at_index", 0)
	if not ip then
		return nil
	end
	return try(s, "peer_by_ip", ip) or try(s, "peer_by_user_id", ip)
end

-- RPC trace ------------------------------------------------------------------

local function fmt_args(n, ...)
	local parts = {}
	for i = 1, n do
		parts[i] = fmt((select(i, ...)))
	end
	return table.concat(parts, ", ")
end

function NetDiag:join_reply_name(code)
	local codes = HostNetworkSession and HostNetworkSession.JOIN_REPLY
	if codes then
		for k, v in pairs(codes) do
			if v == code then
				return k
			end
		end
	end
	return tostring(code)
end

-- set_member_ready(peer_id, value, mode, outfit_versions_str)
NetDiag.MEMBER_READY_MODES = {
	[1] = "ready flag",
	[2] = "streaming %",
	[3] = "outfits loaded reply",
	[4] = "host asks: outfits loaded?"
}

-- Per-RPC tweaks: returns (quiet, suffix).
function NetDiag:annotate(name, quiet, ...)
	if name == "set_member_ready" then
		local mode = select(3, ...)
		-- Streaming progress is sent for every percent, to every peer.
		return quiet or mode == 2, "  [" .. tostring(self.MEMBER_READY_MODES[mode] or mode) .. "]"
	elseif name == "join_request_reply" then
		return quiet, "  = " .. self:join_reply_name((...))
	end
	return quiet, ""
end

-- Our own sync_outfit: flag when the loadout itself changed (not just the version bump on spawn).
function NetDiag:check_own_outfit(outfit_string)
	if type(outfit_string) ~= "string" then
		return ""
	end
	-- Mask and weapons. The version bump on spawn resends the same loadout.
	local parts = { outfit_string:match("^%s*(%S+)") or "" }
	for weapon in outfit_string:gmatch("wpn_fps_[%w_]+") do
		parts[#parts + 1] = weapon
	end
	local head = table.concat(parts, " ")
	local changed = G.own_outfit_head and G.own_outfit_head ~= head
	G.own_outfit_head = head
	return changed and "  [LOADOUT CHANGED]" or ""
end

-- Handler args are (params..., sender). Some handlers have no sender.
function NetDiag:on_rpc_in(name, quiet, ...)
	local n = select("#", ...)
	local sender = n > 0 and select(n, ...) or nil
	local peer
	if type(sender) == "userdata" then
		peer = self:peer_from_rpc(sender)
		n = n - 1
	end

	local key = "<- " .. name
	G.counts[key] = (G.counts[key] or 0) + 1
	G.last_seen[key] = now()

	local extra
	quiet, extra = self:annotate(name, quiet, ...)
	self:log(string.format("<- %s from %s (%s)%s", name, peer and self:peer_label(peer) or "?", fmt_args(n, ...), extra), quiet)
end

function NetDiag:on_rpc_out(peer, name, quiet, ...)
	local key = "-> " .. name
	G.counts[key] = (G.counts[key] or 0) + 1
	G.last_seen[key] = now()

	local extra
	quiet, extra = self:annotate(name, quiet, ...)
	if name == "sync_outfit" then
		extra = extra .. self:check_own_outfit((...))
	end
	if not try(peer, "ip_verified") then
		extra = extra .. "  [not sent: ip not verified]"
	end
	self:log(string.format("-> %s to %s (%s)%s", name, self:peer_label(peer), fmt_args(select("#", ...), ...), extra), quiet)
end

-- Incidents and snapshots ------------------------------------------------------

-- Writes a snapshot block. With a key, fires only once until the condition clears.
function NetDiag:incident(key, reason, dump_background)
	if key then
		if G.fired[key] then
			return
		end
		G.fired[key] = true
	end

	-- One disconnect trips several detectors at once; the first snapshot covers them all.
	local t = now()
	if G.last_incident_t and t - G.last_incident_t < 3 then
		self:log("!! " .. reason .. " (see snapshot above)")
		return
	end
	G.last_incident_t = t

	local out = { "", "==================== " .. stamp() .. "  " .. reason .. " ====================" }
	self:append_snapshot(out)
	if dump_background ~= false then
		self:append_qos(out)
		self:append_quiet(out)
	end
	out[#out + 1] = "==================== end ===================="
	out[#out + 1] = ""
	self:write(table.concat(out, "\n"))
	self:notify(reason)
end

-- Clears a keyed incident so it can fire again.
function NetDiag:clear(key)
	G.fired[key] = nil
end

function NetDiag:append_snapshot(out)
	local t = now()
	out[#out + 1] = string.format("game state: %s (for %ss)", tostring(G.state), G.state_t and (t - G.state_t) or "?")

	if self._loadout_problems and #self._loadout_problems > 0 then
		out[#out + 1] = "your loadout fails the host ownership check: " .. table.concat(self._loadout_problems, "; ")
	end

	if Global.on_server_left_message or Global.on_remove_peer_message then
		out[#out + 1] = string.format("pending message: server_left=%s remove_peer=%s", tostring(Global.on_server_left_message), tostring(Global.on_remove_peer_message))
	end

	local s = session()
	if not s then
		out[#out + 1] = "network session: none"
		return
	end

	out[#out + 1] = "environment: " .. self:environment()
	local is_host = try(s, "is_host")
	out[#out + 1] = string.format("network session: %s | host state: %s | load counter: %s | ok_to_load_level: %s | closing: %s",
		is_host and "host" or "client", tostring(s._state_name), tostring(s._load_counter), tostring(s._received_ok_to_load_level), tostring(s._closing))

	if s._cb_find_game then
		-- request_join goes straight to the host rpc (not NetworkPeer:send) and is resent every 2s.
		local params = s._join_request_params
		local wall = TimerManager and try(TimerManager:wall(), "time")
		out[#out + 1] = string.format("join request: waiting for host reply for %ss | phase: %s | last resend %ss ago",
			G.join_t and (t - G.join_t) or "?",
			type(params) ~= "table" and "none" or (params.ticket and "auth ticket sent (host accepted request_join)" or "request_join (host has not accepted yet)"),
			(wall and s._last_join_request_t) and string.format("%.1f", wall - s._last_join_request_t) or "?")
	end

	local req = s._notify_host_when_outfits_loaded
	if type(req) == "table" then
		out[#out + 1] = string.format("host asked for outfit confirmation %ss ago (request %s, host expects versions %s)",
			G.outfit_req_t and (t - G.outfit_req_t) or "?", tostring(req.request_id), fmt(req.outfit_versions_str))
	end
	out[#out + 1] = string.format("all peer outfit assets loaded: %s | local outfit versions: %s",
		tostring(try(s, "are_all_peer_assets_loaded")), fmt(try(s, "_get_peer_outfit_versions_str")))

	local lp = try(s, "local_peer")
	local lp_id = lp and try(lp, "id")
	if lp and (not lp_id or lp_id == 0) then
		self:append_peer(out, lp, true)
	end
	for id = 1, 4 do
		local p = (lp_id == id) and lp or try(s, "peer", id)
		if p then
			self:append_peer(out, p, p == lp)
		end
	end

	local seen = {}
	for key, when in pairs(G.last_seen) do
		seen[#seen + 1] = string.format("%s %ss ago (x%d)", key, t - when, G.counts[key] or 0)
	end
	table.sort(seen)
	out[#out + 1] = "last seen RPCs:"
	for _, line in ipairs(seen) do
		out[#out + 1] = "  " .. line
	end
end

local function weapon_desc(w)
	if type(w) ~= "table" then
		return "?"
	end
	local skin = type(w.cosmetics) == "table" and w.cosmetics.id
	return tostring(w.factory_id) .. (skin and ("[" .. tostring(skin) .. "]") or "")
end

function NetDiag:append_peer(out, p, is_local)
	local t = now()
	out[#out + 1] = string.format("  peer %s%s%s  %s %s", self:peer_label(p), is_local and " (you)" or "", try(p, "is_host") and " (host)" or "",
		tostring(try(p, "account_type_str")), tostring(try(p, "account_id")))
	out[#out + 1] = string.format("    ip_verified=%s in_lobby=%s loading=%s loaded=%s synched=%s ready=%s dropin=%s streaming=%s drop_in_progress=%s",
		yn(try(p, "ip_verified")), yn(try(p, "in_lobby")), yn(try(p, "loading")), yn(try(p, "loaded")), yn(try(p, "synched")),
		yn(try(p, "waiting_for_player_ready")), yn(try(p, "is_dropin")), tostring(try(p, "streaming_status")), tostring(try(p, "drop_in_progress")))

	local loading = try(p, "is_loading_outfit_assets")
	local id = try(p, "id")
	local queued = Global.peer_loading_outfit_assets and id and Global.peer_loading_outfit_assets[id]
	out[#out + 1] = string.format("    outfit: loaded=%s loading_assets=%s%s version=%s outfit_ok_for_host=%s%s",
		yn(try(p, "is_outfit_loaded")), yn(loading), (loading and p._netdiag_outfit_t) and (" for " .. (t - p._netdiag_outfit_t) .. "s") or "",
		tostring(try(p, "outfit_version")), tostring(try(p, "other_peer_outfit_loaded_status")), queued and " [queued behind another peer's outfit load]" or "")

	local o = try(p, "blackmarket_outfit")
	if type(o) == "table" then
		out[#out + 1] = string.format("    wears: mask=%s primary=%s secondary=%s melee=%s suit=%s/%s gloves=%s armor=%s",
			tostring(o.mask and o.mask.mask_id), weapon_desc(o.primary), weapon_desc(o.secondary), tostring(o.melee_weapon),
			tostring(o.player_style), tostring(o.suit_variation), tostring(o.glove_id), tostring(o.armor))
	end

	if loading and type(p._outfit_assets) == "table" then
		local streaming = {}
		for asset_type, list in pairs(p._outfit_assets) do
			if type(list) == "table" then
				for asset_id, data in pairs(list) do
					if type(data) == "table" and data.is_streaming then
						streaming[#streaming + 1] = tostring(asset_type) .. "." .. tostring(asset_id) .. "=" .. tostring(data.name and try(data.name, "key") or "?")
					end
				end
			end
		end
		table.sort(streaming)
		out[#out + 1] = "    still streaming: " .. (#streaming > 0 and table.concat(streaming, " ") or "(none)") ..
			(p._all_outfit_load_requests_sent and "" or "  [not all load requests sent yet]")
	end

	if not is_local then
		local rpc = try(p, "rpc")
		if rpc then
			out[#out + 1] = string.format("    connection: %s qos=%s silent=%ss send_queue=%s",
				NetDiag.rpc_desc(rpc), fmt_table(try(p, "qos")), tostring(try(Network, "receive_silent_time", rpc)), fmt_table(try(Network, "get_connection_send_status", rpc)))
		else
			out[#out + 1] = "    connection: no rpc"
		end
		out[#out + 1] = string.format("    handshakes=%s mods=%s", fmt_table(try(p, "handshakes")),
			type(try(p, "synced_mods")) == "table" and #try(p, "synced_mods") or "?")
	end
	self:append_link(out, p)
end

function NetDiag:append_qos(out)
	if #G.qos == 0 then
		return
	end
	out[#out + 1] = "connection samples (every " .. self.QOS_INTERVAL .. "s):"
	for _, line in ipairs(G.qos) do
		out[#out + 1] = "  " .. line
	end
end

-- Background traffic since the previous incident.
function NetDiag:append_quiet(out)
	local first = math.max(G.dumped_seq + 1, G.quiet_seq - self.QUIET_RING_SIZE + 1, 1)
	out[#out + 1] = "background traffic since previous incident:"
	if first > G.quiet_seq then
		out[#out + 1] = "  (none)"
	end
	for i = first, G.quiet_seq do
		out[#out + 1] = "  " .. tostring(G.quiet[(i - 1) % self.QUIET_RING_SIZE + 1])
	end
	G.dumped_seq = G.quiet_seq
end

-- Watchdog -------------------------------------------------------------------

function NetDiag:update(dt)
	-- os.clock is wall time on Windows. The first update after a load has no previous frame.
	local now = os.clock()
	local frame = self._frame_t and now - self._frame_t
	self._frame_t = now
	if frame and frame >= self.HITCH_SECONDS then
		self:log(string.format("hitch: %d ms frame", frame * 1000))
	end

	self._acc = self._acc + (dt or 0)
	if self._acc < self.TICK_INTERVAL then
		return
	end
	self._qos_acc = self._qos_acc + self._acc
	self._acc = 0

	local ok, err = pcall(self.tick, self)
	if not ok then
		self:internal_error("tick", err)
	end
end

function NetDiag:tick()
	-- Marks when this mod first runs after a load, to tell whether a crash happened before or after it.
	if not self._ticked then
		self._ticked = true
		self:log("first update after load")
	end
	self:hook_system_menu()
	self:check_state()
	self:check_own_loadout()

	if not G.env_logged and managers.user then
		G.env_logged = true
		self:log("environment: " .. self:environment())
		pcall(self.dump_engine_api, self)
	end

	local s = session()
	if not s then
		G.join_t = nil
		G.outfit_req_t = nil
		G.fired = {}
		return
	end

	local t = now()

	if self._qos_acc >= self.QOS_INTERVAL then
		self._qos_acc = 0
		self:sample_qos(s)
	end

	-- A: join request unanswered.
	if s._cb_find_game and G.join_t then
		if t - G.join_t >= self.JOIN_PENDING then
			self:incident("join_pending", string.format("Stuck: host has not answered the join request for %ss (%s)", t - G.join_t, self:join_pending_verdict(s)))
		end
	else
		self:clear("join_pending")
	end

	-- B: host asked "are all outfits loaded?" and we have not answered yet.
	if s._notify_host_when_outfits_loaded then
		G.outfit_req_t = G.outfit_req_t or t
		if t - G.outfit_req_t >= self.OUTFIT_CONFIRM then
			self:incident("outfit_confirm", string.format("Stuck: host has been waiting %ss for our outfit-loaded confirmation", t - G.outfit_req_t))
		end
	else
		G.outfit_req_t = nil
		self:clear("outfit_confirm")
	end

	-- C: a peer's outfit assets are still streaming.
	local lp = try(s, "local_peer")
	for id = 0, 4 do
		local p = (id == 0) and lp or try(s, "peer", id)
		if p and (id == 0 or p ~= lp) then
			local key = "outfit_loading_" .. tostring(try(p, "id"))
			if try(p, "is_loading_outfit_assets") and p._netdiag_outfit_t then
				if t - p._netdiag_outfit_t >= self.OUTFIT_LOADING then
					self:incident(key, string.format("Stuck: outfit of peer %s still loading after %ss", self:peer_label(p), t - p._netdiag_outfit_t))
				end
			else
				self:clear(key)
			end
		end
	end

	-- D: sitting in a waiting state.
	if self.WAITING_STATES[G.state] and G.state_t and t - G.state_t >= self.WAITING_STATE then
		self:incident("waiting_state", string.format("Possibly stuck: in %s for %ss", G.state, t - G.state_t))
	end

	-- G: per-peer link traces (first packet, qos per second).
	self:check_links(s)

	-- F: we are host and a joiner is not getting in.
	if try(s, "is_host") then
		self:check_host_joins(s, t)
	end

	-- H: login ticket for a joiner asked for but not back (healthy: well under a second).
	for _, tk in pairs(self._tickets) do
		if not tk.warned and os.clock() - tk.t >= self.TICKET_SLOW then
			tk.warned = true
			self:log(string.format("auth: still waiting for the login ticket for %s after %.0fs (%s); the joiner can't get in until it arrives", tk.label, os.clock() - tk.t, tk.via))
		end
	end

	-- E: host went silent (usually comes right before a disconnect).
	local host = not try(s, "is_host") and try(s, "server_peer")
	local rpc = host and try(host, "rpc")
	local silent = rpc and try(Network, "receive_silent_time", rpc)
	if type(silent) == "number" and silent >= self.HOST_SILENT then
		self:incident("host_silent", string.format("Nothing received from host for %.1fs", silent))
	elseif type(silent) ~= "number" or silent < 1 then
		self:clear("host_silent")
	end
end

function NetDiag:check_state()
	local name = game_state_machine and try(game_state_machine, "current_state_name")
	if not name or name == G.state then
		return
	end
	self:log(string.format("game state %s -> %s", G.state or "(start)", name))
	G.state = name
	G.state_t = now()
	self:clear("waiting_state")
	if self.FAIL_STATES[name] then
		self:incident(nil, "Entered game state " .. name)
	end
end

function NetDiag:sample_qos(s)
	local parts = {}
	local lp = try(s, "local_peer")
	for id = 1, 4 do
		local p = try(s, "peer", id)
		if p and p ~= lp then
			local rpc = try(p, "rpc")
			local qos = try(p, "qos")
			local silent = rpc and try(Network, "receive_silent_time", rpc)
			parts[#parts + 1] = string.format("%d: ping=%s silent=%s", id,
				tostring(type(qos) == "table" and qos.ping or "?"), type(silent) == "number" and string.format("%.1f", silent) or "?")
		end
	end
	if #parts == 0 then
		return
	end
	table.insert(G.qos, stamp() .. "  " .. table.concat(parts, "  |  "))
	while #G.qos > self.QOS_SAMPLES do
		table.remove(G.qos, 1)
	end
end

-- Own loadout vs. the host's cheat check ------------------------------------------
-- Mirrors NetworkPeer:_verify_outfit_data, which every host runs on joiners, but checks this
-- account's real DLC ownership. DLC unlocker mods make items equippable locally; hosts still
-- ask Steam and flag them as "invalid weapon or weapon mod" / "invalid mask" (auto-kick if enabled).

local MASK_PARTS = { color_a = "materials", color_b = "materials", color_c = "materials", material = "materials", pattern = "textures" }

local function missing_dlcs(item_data)
	local list = {}
	local main = item_data.dlc or (managers.dlc and try(managers.dlc, "global_value_to_dlc", item_data.global_value))
	if main then
		list[#list + 1] = main
	end
	for _, dlc in ipairs(item_data.dlc_list or {}) do
		list[#list + 1] = dlc
	end

	local missing = {}
	for _, dlc in ipairs(list) do
		local data = Global.dlc_manager and Global.dlc_manager.all_dlc_data and Global.dlc_manager.all_dlc_data[dlc]
		-- Hosts check Steam ownership of app_id; entries without one cannot be checked from here.
		if data and not data.external and data.app_id then
			local owned = try(Distribution, "is_product_owned", data.app_id) or try(Distribution, "is_product_installed", data.app_id)
			if not owned then
				missing[#missing + 1] = tostring(dlc)
			end
		end
	end
	return missing
end

local function item_name(data)
	local name = data and data.name_id and managers.localization and try(managers.localization, "text", data.name_id)
	return type(name) == "string" and name ~= "" and name or nil
end

function NetDiag:verify_outfit(outfit)
	local problems = {}
	local bm = tweak_data.blackmarket

	local function check(kind, tweak, id)
		local data = tweak and tweak[id]
		local label = kind .. " " .. tostring(id)
		if not data then
			problems[#problems + 1] = label .. ": not in the game data (custom item)"
			return
		end
		label = label .. (item_name(data) and (" (" .. item_name(data) .. ")") or "")
		if data.unatainable then
			problems[#problems + 1] = label .. ": unobtainable"
			return
		end
		if data.unlocked or data.is_a_unlockable or data.is_an_unlockable or data.skip_cheat_verification then
			return
		end
		local missing = missing_dlcs(data)
		if #missing > 0 then
			problems[#problems + 1] = label .. ": needs DLC " .. table.concat(missing, ", ")
		end
	end

	local mask = outfit.mask
	if type(mask) == "table" then
		check("mask", bm.masks, mask.mask_id)
		local mask_tweak = bm.masks[mask.mask_id]
		for part, item in pairs(mask.blueprint or {}) do
			local lookup = MASK_PARTS[part]
			local default = mask_tweak and mask_tweak.default_blueprint and mask_tweak.default_blueprint[lookup]
			if lookup and type(item) == "table" and default ~= item.id then
				check("mask " .. part, bm[lookup], item.id)
			end
		end
	end

	for _, slot in ipairs({ "primary", "secondary" }) do
		local w = outfit[slot]
		if type(w) == "table" and w.factory_id then
			local weapon_id = managers.weapon_factory:get_weapon_id_by_factory_id(w.factory_id)
			check(slot .. " weapon", tweak_data.weapon, weapon_id)

			local cosmetics_id = w.cosmetics and w.cosmetics.id
			local skin_blueprint, is_color = managers.weapon_factory:get_cosmetics_blueprint_by_weapon_id(weapon_id, cosmetics_id)
			local safe = {}
			for _, part in ipairs(skin_blueprint or {}) do
				safe[part] = true
			end
			for _, part in ipairs(managers.weapon_factory:get_default_blueprint_by_factory_id(w.factory_id) or {}) do
				safe[part] = true
			end
			for _, part in pairs(w.blueprint or {}) do
				if not safe[part] then
					check(slot .. " mod", bm.weapon_mods, part)
				end
			end

			local color = is_color and bm.weapon_skins[cosmetics_id]
			if color and color.is_a_color_skin then
				local missing = missing_dlcs(color)
				if #missing > 0 then
					problems[#problems + 1] = slot .. " weapon color " .. tostring(cosmetics_id) .. ": needs DLC " .. table.concat(missing, ", ")
				end
			end
		end
	end

	if outfit.melee_weapon then
		check("melee", bm.melee_weapons, outfit.melee_weapon)
	end
	return problems
end

-- Re-checked whenever the equipped loadout changes (one outfit_string() per tick otherwise).
function NetDiag:check_own_loadout()
	local bm = managers.blackmarket
	local str = bm and tweak_data and managers.weapon_factory and try(bm, "outfit_string")
	if type(str) ~= "string" or str == self._checked_outfit then
		return
	end
	self._checked_outfit = str

	local outfit = try(bm, "unpack_outfit_from_string", str)
	if type(outfit) ~= "table" then
		return
	end
	local ok, problems = pcall(self.verify_outfit, self, outfit)
	if not ok then
		self:internal_error("loadout check", problems)
		return
	end
	self._loadout_problems = problems

	local summary = table.concat(problems, "; ")
	if summary == (G.loadout_summary or "") then
		return
	end
	G.loadout_summary = summary
	if #problems > 0 then
		self:log("loadout check: hosts will flag this loadout as invalid: " .. summary)
		self:notify("Hosts will flag your loadout: " .. problems[1] .. (#problems > 1 and string.format(" (+%d more, see log)", #problems - 1) or ""))
	else
		self:log("loadout check: OK, every item passes the host's ownership check")
	end
end

-- Host: stuck joiners -------------------------------------------------------------

NetDiag._host_joins = {}

-- Returns causes, each { text, suspects = { peers... }, hold = bool }, mirroring the checks
-- HostNetworkSession runs before a drop-in (handshakes, outfit confirmations, pause confirmations, hold).
function NetDiag:diagnose_joiner(s, p)
	local causes = {}
	local id = try(p, "id")
	local peers = try(s, "peers") or {}
	local function add(text, suspects, hold)
		causes[#causes + 1] = { text = text, suspects = suspects or {}, hold = hold }
	end

	if not try(p, "loaded") then
		add(string.format("%s is still loading the level (drop-in %s%%)", self:peer_label(p), tostring(try(p, "drop_in_progress") or 0)))
		return causes
	end

	local p_hs = try(p, "handshakes") or {}
	for oid, o in pairs(peers) do
		if oid ~= id and try(o, "loaded") then
			local o_hs = try(o, "handshakes") or {}
			if p_hs[oid] ~= true or o_hs[id] ~= true then
				add(string.format("%s and %s are not connected to each other (%s / %s)", self:peer_label(p), self:peer_label(o),
					tostring(p_hs[oid]), tostring(o_hs[id])), { p, o })
			end
		end
	end

	if not try(s, "are_all_peer_assets_loaded") then
		local loading = {}
		for _, o in pairs(peers) do
			if try(o, "is_loading_outfit_assets") then
				loading[#loading + 1] = self:peer_label(o)
			end
		end
		add("you are still loading outfits of: " .. (#loading > 0 and table.concat(loading, ", ") or "?"))
	end

	for _, o in pairs(peers) do
		if try(o, "waiting_for_player_ready") and not try(o, "other_peer_outfit_loaded_status") then
			add(self:peer_label(o) .. " has not confirmed loading everyone's outfits", { o })
		end
		if o ~= p and try(o, "is_expecting_pause_confirmation", id) == "asked" then
			add(self:peer_label(o) .. " has not confirmed the drop-in pause", { o })
		end
	end

	if managers.wait and try(managers.wait, "is_waiting", id) then
		add(string.format("%s is held by your drop-in setting (option %s): waiting for you to let them in",
			self:peer_label(p), tostring(Global.game_settings and Global.game_settings.drop_in_option)), nil, true)
	end

	if #causes == 0 then
		add(string.format("no blocker found (synched=%s, spawn called=%s)", yn(try(p, "synched")), yn(try(p, "spawn_unit_called"))))
	end
	return causes
end

function NetDiag:check_host_joins(s, t)
	if not s._game_started then
		self._host_joins = {}
		return
	end

	local seen = {}
	for id, p in pairs(try(s, "peers") or {}) do
		seen[id] = true
		local entry = self._host_joins[id]
		if entry and entry.peer ~= p then
			entry = nil
		end
		if try(p, "spawn_unit_called") then
			self._host_joins[id] = nil
			if entry and entry.reported then
				self:log(string.format("host: %s got in after %ss", self:peer_label(p), t - entry.t))
			end
		else
			if not entry then
				entry = { peer = p, t = t }
				self._host_joins[id] = entry
			end
			if not entry.reported and t - entry.t >= self.HOST_JOIN_STUCK then
				entry.reported = true
				self:report_stuck_joiner(s, p, t - entry.t)
			end
		end
	end
	for id in pairs(self._host_joins) do
		if not seen[id] then
			self._host_joins[id] = nil
		end
	end
end

function NetDiag:report_stuck_joiner(s, p, waited)
	local causes = self:diagnose_joiner(s, p)
	local out = { "", string.format("==================== %s  Host: %s stuck joining for %ss ====================", stamp(), self:peer_label(p), waited) }
	for _, c in ipairs(causes) do
		out[#out + 1] = "  cause: " .. c.text
	end
	self:append_snapshot(out)
	out[#out + 1] = "==================== end ===================="
	self:write(table.concat(out, "\n"))

	self:notify(string.format("%s stuck joining: %s", try(p, "name") or "?", causes[1].text))
end

-- Lobby listing and unanswered joins --------------------------------------------

function NetDiag:describe_lobby(room, attributes)
	local n = type(attributes) == "table" and type(attributes.numbers) == "table" and attributes.numbers or {}
	local function num(i)
		return type(n[i]) == "number" and n[i] or nil
	end
	local level = num(1) and tweak_data.levels and try(tweak_data.levels, "get_level_name_from_index", num(1) % 1000)
	return string.format("host %s (lvl %s), heist %s, difficulty %s, state %s, players %s, drop-in %s, permission %s, kick option %s, crime spree %s",
		tostring(room.owner_name), tostring(room.owner_level), tostring(level),
		tostring(num(2) and try(tweak_data, "index_to_difficulty", num(2))),
		tostring(num(4) and try(tweak_data, "index_to_server_state", num(4)) or num(4)),
		tostring(num(5)), tostring(num(6)), tostring(num(3) and try(tweak_data, "index_to_permission", num(3))),
		tostring(num(8)), tostring(room.crime_spree))
end

-- A vanilla host replies to every join request it processes, even to refuse. Silence while the
-- connection itself works means the host's game received the request but did not handle it.
function NetDiag:join_pending_verdict(s)
	local host = try(s, "server_peer")
	local rpc = host and try(host, "rpc")
	if not rpc then
		return "no connection to host"
	end
	local silent = try(Network, "receive_silent_time", rpc)
	local q = try(host, "qos")
	q = type(q) == "table" and q or {}
	if type(silent) == "number" and silent < 2 and (q.pending or 0) == 0 and (q.unacknowledged or 0) <= 1 then
		return string.format("connection works: host acknowledges our packets, ping %s ms, but its game has not answered: busy (loading/restarting), not hosting at the moment, or a host-side mod dropped it",
			type(q.ping) == "number" and string.format("%.0f", q.ping) or "?")
	end
	return string.format("connection problem: last packet %s s ago, pending %s, unacked %s", tostring(silent), tostring(q.pending), tostring(q.unacknowledged))
end

-- Peer-to-peer links -----------------------------------------------------------
-- Every peer (host included) gets a per-second trace of its connection for the first
-- LINK_TRACE_SECONDS: when the first packet arrived, qos (ping, loss, pending, unacked,
-- up/down kbps, window), send queue, ip_verified. A link that never receives a packet
-- is reported with the full trace, so it shows whether we were sending, whether anything
-- was acknowledged, and whether a connection object even existed.

NetDiag.LINK_TRACE_SECONDS = 90
NetDiag.LINK_DEAD = 15 -- no packet ever received after this many seconds
-- A new link to someone whose previous link failed less than this long ago counts as a retry.
NetDiag.RETRY_WINDOW = 600
NetDiag._links = setmetatable({}, { __mode = "k" })

local function wall()
	local timer = TimerManager and try(TimerManager, "wall")
	return timer and try(timer, "time") or os.time()
end

local function rpc_desc(rpc)
	if not rpc then
		return "no rpc"
	end
	return tostring(try(rpc, "protocol_at_index", 0)) .. " " .. tostring(try(rpc, "ip_at_index", 0))
end
NetDiag.rpc_desc = rpc_desc

function NetDiag:environment()
	local function v(f)
		local ok, r = pcall(f)
		return ok and tostring(r) or "?"
	end
	return string.format("matchmaking protocol=%s network protocol=%s | steam=%s epic=%s steam_mm=%s | net_forwarding=%s packet_throttling=%s compression=%s",
		v(function() return SystemInfo:matchmaking_protocol() end),
		v(function() return DistributionMatchmaking:network_protocol() end),
		tostring(IS_STEAM), tostring(IS_EPIC), tostring(IS_STEAM_MM),
		v(function() return managers.user:get_setting("net_forwarding") end),
		v(function() return managers.user:get_setting("net_packet_throttling") end),
		v(function() return managers.user:get_setting("net_use_compression") end))
end

function NetDiag:link_sample(p, el)
	local rpc = try(p, "rpc")
	local q = rpc and try(p, "qos")
	q = type(q) == "table" and q or {}
	local silent = rpc and try(Network, "receive_silent_time", rpc)
	local function n(x)
		return type(x) == "number" and string.format("%.4g", x) or tostring(x)
	end
	return string.format("+%5.1fs rx_silent=%s ping=%s rpc_ping=%s loss=%s pending=%s unacked=%s up=%skbps down=%skbps window=%s verified=%s sendq=%s",
		el, n(silent), n(q.ping), n(rpc and try(rpc, "ping_at_index", 0)), n(q.packet_loss), n(q.pending), n(q.unacknowledged), n(q.up_kbps),
		n(q.down_kbps), n(q.window), yn(try(p, "ip_verified")), fmt_table(rpc and try(Network, "get_connection_send_status", rpc)))
end

function NetDiag:check_links(s)
	local t = wall()
	for _, p in pairs(try(s, "peers") or {}) do
		local link = self._links[p]
		if not link then
			-- Own clock: peer creation_t is on a different timer (gave negative times in game).
			link = { t0 = t, samples = {} }
			self._links[p] = link
			-- A brand-new connection also starts with a silent time near 0, so "receiving" can only be
			-- decided later: silent time must fall below the time we have been watching.
			local rpc = try(p, "rpc")
			self:start_attempt(p, link, rpc)
			self:log(string.format("link: tracking %s (%s, %s, connection %s)%s", self:peer_label(p), tostring(try(p, "account_type_str")),
				rpc_desc(rpc), tostring(link.rpc_id), link.continued and string.format(" attempt %d continued after a load", link.attempt)
				or link.attempt > 1 and string.format(" RETRY attempt %d", link.attempt) or ""))
			if rpc and not G.rpc_api_dumped then
				G.rpc_api_dumped = true
				pcall(self.dump_engine_api, self, "rpc", rpc)
			end
			link.rpc_obj = rpc
		end

		-- Another mod (Link Retry) can swap the peer's connection object. A new connection's silent
		-- time starts near 0, which would read as "received", so restart the watch on the new one.
		local current = try(p, "rpc")
		if current ~= link.rpc_obj then
			link.rpc_obj = current
			if not link.first_rx then
				link.t0 = t
				self:log(string.format("link: connection to %s replaced (%s), watching the new one", self:peer_label(p), rpc_desc(current)))
			end
		end

		local el = t - link.t0
		if not link.done then
			local rpc = try(p, "rpc")
			local silent = rpc and try(Network, "receive_silent_time", rpc)
			if not link.first_rx and type(silent) == "number" and silent < el - 0.5 then
				link.first_rx = el - silent
				self:log(string.format("link: first packet from %s after %.1fs", self:peer_label(p), link.first_rx))
				self:on_link_connected(p, link)
			end
			if not link.verified_t and try(p, "ip_verified") then
				link.verified_t = el
			end

			link.samples[#link.samples + 1] = self:link_sample(p, el)

			if not link.first_rx and not link.reported and el >= self.LINK_DEAD then
				link.reported = true
				self:report_dead_link(s, p, link, el)
			end

			if el >= self.LINK_TRACE_SECONDS or #link.samples >= self.LINK_TRACE_SECONDS + 5 then
				link.done = true
				if link.first_rx then
					self:log(string.format("link: %s OK (first packet %.1fs, verified %s)", self:peer_label(p), link.first_rx,
						link.verified_t and string.format("%.1fs", link.verified_t) or "never"))
				end
			end
		end
	end
end

-- Link attempts, kept in Global across lobby rejoins (keyed by the player's user id), so a
-- leave-and-rejoin shows up as attempt 1 (failed) followed by attempt 2.
function NetDiag:start_attempt(p, link, rpc)
	link.user = tostring(try(p, "user_id") or try(p, "name") or "?")
	link.rpc_id = rpc and tostring(try(rpc, "key") or try(rpc, "to_string")) or "none"
	G.link_history = G.link_history or {}
	local prev = G.link_history[link.user]
	-- A level load in the middle of an attempt rebuilds the Lua state without closing the link:
	-- same attempt, carried on, not a new one.
	if prev and not prev.connected and not prev.ended and os.time() - prev.started <= self.RETRY_WINDOW then
		link.attempt = prev.attempt
		link.prev = prev.prev
		link.continued = true
		return
	end
	-- Retry: the previous link to this player never received a packet, and ended recently.
	if prev and not prev.connected and prev.ended and os.time() - prev.ended <= self.RETRY_WINDOW then
		link.attempt = prev.attempt + 1
		link.prev = prev
	else
		link.attempt = 1
	end
	G.link_history[link.user] = { attempt = link.attempt, started = os.time(), name = tostring(try(p, "name")), rpc_id = link.rpc_id, prev = link.prev }
end

function NetDiag:on_link_connected(p, link)
	local rec = G.link_history and G.link_history[link.user]
	if rec then
		rec.connected = true
		rec.first_rx = link.first_rx
	end
	local prev = link.prev
	if prev then
		self:log(string.format("link: RETRY WORKED with %s: attempt %d connected after %.1fs. Attempt %d waited %.0fs with no packet and ended %ds before this one began. Connection %s -> %s (%s)",
			self:peer_label(p), link.attempt, link.first_rx, prev.attempt, prev.waited or -1, rec and prev.ended and (rec.started - prev.ended) or -1,
			tostring(prev.rpc_id), tostring(link.rpc_id), prev.rpc_id == link.rpc_id and "same connection object" or "new connection object"))
	end
end

-- Called when a peer is removed or the network stops: closes the attempt and, if no packet ever
-- arrived, writes how long we waited and the last samples (also when we left before LINK_DEAD).
function NetDiag:finalize_link(p, reason)
	local link = p and self._links[p]
	if not link or link.final then
		return
	end
	link.final = true
	local waited = wall() - link.t0
	local rec = G.link_history and G.link_history[link.user]
	if rec and not rec.connected then
		rec.waited = waited
		rec.ended = os.time()
	end
	if link.first_rx then
		return
	end

	local out = { string.format("%s  link: GAVE UP on %s after %.0fs without a packet (%s), attempt %d, connection %s",
		stamp(), self:peer_label(p), waited, tostring(reason), link.attempt or 1, tostring(link.rpc_id)) }
	out[#out + 1] = "    verdict: " .. self:link_verdict(p)
	for i = math.max(1, #link.samples - 4), #link.samples do
		out[#out + 1] = "      " .. link.samples[i]
	end
	self:write(table.concat(out, "\n"))
end

function NetDiag:link_verdict(p)
	local rpc = try(p, "rpc")
	if not rpc then
		return "no connection object: this game never opened a connection to them (see the 'host introduced' line)"
	end
	local q = try(p, "qos")
	q = type(q) == "table" and q or {}
	if type(q.up_kbps) == "number" and q.up_kbps > 0.1 then
		return "we are sending but nothing arrives: their side is not receiving/answering, or the path between the two of you is blocked"
	end
	if type(q.pending) == "number" and q.pending > 0 then
		return "packets are queued but not leaving: the connection never got established (NAT traversal / relay failed)"
	end
	return "connection exists but no traffic either way"
end

function NetDiag:report_dead_link(s, p, link, el)
	local out = { "", string.format("==================== %s  Direct link to %s never came up (no packet in %.0fs) ====================", stamp(), self:peer_label(p), el) }
	out[#out + 1] = "verdict: " .. self:link_verdict(p)
	out[#out + 1] = "environment: " .. self:environment()
	out[#out + 1] = string.format("host link: %s | our server protocol: %s", rpc_desc(try(try(s, "server_peer"), "rpc")), tostring(s._server_protocol))
	out[#out + 1] = "their connection: " .. rpc_desc(try(p, "rpc"))
	link.in_report = true
	self:append_peer(out, p, false)
	link.in_report = nil
	out[#out + 1] = "per-second trace:"
	for _, line in ipairs(link.samples) do
		out[#out + 1] = "  " .. line
	end
	out[#out + 1] = "==================== end ===================="
	self:write(table.concat(out, "\n"))
	self:notify("No connection to " .. tostring(try(p, "name")) .. " (see log)")
end

function NetDiag:append_link(out, p)
	local link = self._links[p]
	if not link then
		return
	end
	out[#out + 1] = string.format("    link: first packet %s, verified %s, %d samples",
		link.first_rx and string.format("%.1fs", link.first_rx) or "NEVER", link.verified_t and string.format("%.1fs", link.verified_t) or "never", #link.samples)
	-- The dead-link report prints the full trace itself.
	if not link.first_rx and not link.in_report then
		for i = math.max(1, #link.samples - 9), #link.samples do
			out[#out + 1] = "      " .. link.samples[i]
		end
	end
end

-- Once per launch: names of engine functions, to find more connection introspection later.
function NetDiag:dump_engine_api(extra_name, extra_obj)
	local function methods(obj)
		local names, seen = {}, {}
		local ok, mt = pcall(getmetatable, obj)
		local sources = { type(obj) == "table" and obj or false, ok and type(mt) == "table" and type(mt.__index) == "table" and mt.__index or false }
		for i = 1, 2 do
			if sources[i] then
				for k in pairs(sources[i]) do
					if type(k) == "string" and not seen[k] then
						seen[k] = true
						names[#names + 1] = k
					end
				end
			end
		end
		table.sort(names)
		return names
	end

	local f = io.open(self._log_dir .. "engine_api.txt", extra_name and "a" or "w")
	if not f then
		return
	end
	local targets = extra_name and { [extra_name] = extra_obj } or { Network = Network, SystemInfo = SystemInfo, DistributionMatchmaking = DistributionMatchmaking, Steam = Steam }
	for name, obj in pairs(targets) do
		if obj ~= nil then
			f:write(name, " (", type(obj), "):\n  ", table.concat(methods(obj), " "), "\n\n")
		end
	end
	f:close()
end

-- Every dialog the game shows (join failures, "connection to host lost", kicks) goes through here.
function NetDiag:hook_system_menu()
	local sm = managers.system_menu
	if not sm or sm._netdiag_hooked or type(sm.show) ~= "function" then
		return
	end
	sm._netdiag_hooked = true
	local orig = sm.show
	sm.show = function(menu, data, ...)
		local ok, err = pcall(self.on_dialog, self, data)
		if not ok then
			self:internal_error("dialog", err)
		end
		return orig(menu, data, ...)
	end
end

function NetDiag:on_dialog(data)
	if type(data) ~= "table" then
		return
	end
	local text = tostring(data.text or ""):gsub("%s+", " ")
	self:log(string.format("dialog [%s] %s: %s", tostring(data.id), tostring(data.title), text:sub(1, 200)))
end

-- Setup ----------------------------------------------------------------------

NetDiag:init_log()
NetDiag:log("--- scripts loaded (menu/heist transition) ---")

Hooks:Add("MenuUpdate", "NetDiag_MenuUpdate", function(t, dt)
	NetDiag:update(dt)
end)
Hooks:Add("GameSetupUpdate", "NetDiag_GameSetupUpdate", function(t, dt)
	NetDiag:update(dt)
end)
-- Drop-in pauses the game; the normal update does not run then.
Hooks:Add("GameSetupPausedUpdate", "NetDiag_GameSetupPausedUpdate", function(t, dt)
	NetDiag:update(dt)
end)
