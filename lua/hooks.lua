if not _G.NetDiag then
	dofile(ModPath .. "lua/core.lua")
end

local D = NetDiag
local try = D.try
local script = RequiredScript

if script == "lib/network/base/networkmanager" then
	D:wrap(NetworkManager, "start_client", function()
		D:log("network: start client")
	end)
	D:wrap(NetworkManager, "host_game", function()
		D:log("network: host game")
	end)
	D:wrap(NetworkManager, "join_game_at_host_rpc", function(_, host_rpc, is_invite)
		D:log(string.format("network: join game at host %s (invite=%s)", tostring(try(host_rpc, "ip_at_index", 0)), tostring(is_invite)))
	end)
	D:wrap(NetworkManager, "queue_stop_network", function()
		D:log("network: stop queued" .. D:stack())
	end)
	D:wrap(NetworkManager, "stop_network", function(self, clean)
		-- Leaving the lobby: close every link that is still being watched.
		local s = self._session
		for _, p in pairs(s and try(s, "peers") or {}) do
			D:finalize_link(p, "left the lobby")
		end
		if self._started then
			D:log("network: stopped (clean=" .. tostring(clean) .. ")" .. D:stack())
		end
	end)

elseif script == "lib/network/base/networkpeer" then
	-- Outgoing connection RPCs. Called for every packet, so the untraced path is one table lookup.
	D:replace(NetworkPeer, "send", function(orig)
		local rpcs = D.RPC
		return function(peer, func_name, ...)
			local quiet = rpcs[func_name]
			if quiet ~= nil then
				local ok, err = pcall(D.on_rpc_out, D, peer, func_name, quiet, ...)
				if not ok then
					D:internal_error("send", err)
				end
			end
			return orig(peer, func_name, ...)
		end
	end)
	D:wrap(NetworkPeer, "_reload_outfit", function(peer)
		peer._netdiag_outfit_t = os.time()
	end)

	-- Connection lifecycle of each peer object.
	D:wrap(NetworkPeer, "set_rpc", function(peer, rpc)
		D:log(string.format("p2p: connection object for %s: %s", D:peer_label(peer), D.rpc_desc(rpc)))
	end)
	D:wrap(NetworkPeer, "set_ip_verified", function(peer, state)
		if try(peer, "ip_verified") ~= state then
			D:log(string.format("p2p: %s ip_verified -> %s", D:peer_label(peer), tostring(state)))
		end
	end)
	-- Host only: the login ticket sent to a joiner (request_join_auth). The game asks the account
	-- service for it and waits with no timeout; if it never comes, the joiner keeps re-sending
	-- request_join until it gives up. The callback is passed through unchanged.
	D:replace(NetworkPeer, "create_ticket", function(orig)
		return function(peer, account_id, callback, ...)
			local entry
			local ok = pcall(function()
				local tdvs = rawget(_G, "TDVS")
				local via = (tdvs and tdvs.should_use and tdvs:should_use()) and "account service (TDVS)" or "Steam"
				entry = { t = os.clock(), label = D:peer_label(peer), via = via }
				D._tickets[peer] = entry
				D:log(string.format("auth: asking %s for a login ticket for %s", via, entry.label))
			end)
			local cb = callback
			if ok and entry and type(callback) == "function" then
				cb = function(ticket, ...)
					pcall(function()
						D._tickets[peer] = nil
						local len = type(ticket) == "string" and #ticket or 0
						D:log(string.format("auth: login ticket for %s ready after %.1fs (%s)%s", entry.label, os.clock() - entry.t,
							len > 0 and (len .. " chars") or "EMPTY", entry.warned and " (late)" or ""))
					end)
					return callback(ticket, ...)
				end
			end
			return orig(peer, account_id, cb, ...)
		end
	end)

	-- Host only: whether each client reported a working connection to each other client.
	D:wrap(NetworkPeer, "set_handshake_status", function(peer, introduced_peer_id, status)
		D:log(string.format("host: handshake %s -> peer %s = %s", D:peer_label(peer), tostring(introduced_peer_id), tostring(status)))
	end)

elseif script == "lib/network/base/basenetworksession" then
	local S = BaseNetworkSession

	-- Runs before the peer is removed, so the snapshot still shows it.
	D:wrap(S, "remove_peer", function(self, peer, peer_id, reason)
		D:finalize_link(peer, "removed: " .. tostring(reason))
		local tk = D._tickets[peer]
		if tk then
			D._tickets[peer] = nil
			D:log(string.format("auth: login ticket for %s never arrived (asked %.1fs before the player was removed)", tk.label, os.clock() - tk.t))
		end
		local lp = try(self, "local_peer")
		-- A real timeout follows many seconds of silence. "lost" with fresh packets means the other side closed the connection.
		local rpc = try(peer, "rpc")
		local silent = rpc and try(Network, "receive_silent_time", rpc)
		local how = ""
		if type(silent) == "number" then
			how = string.format(" (last packet %.1fs ago%s)", silent, (reason == "lost" and silent < 3) and ": closed by the other side, not a timeout" or "")
		end
		D:log(string.format("peer removed: %s reason=%s%s", D:peer_label(peer), tostring(reason), how))
		if peer_id == 1 and not try(self, "is_host") then
			D:incident(nil, string.format("Host removed from session (reason: %s)", tostring(reason)))
		elseif peer ~= lp and reason ~= "left" then
			local out = {}
			D:append_peer(out, peer, false)
			D:write(table.concat(out, "\n"))
		end
	end)
	D:wrap(S, "on_peer_lost", function(_, peer)
		D:log("connection lost: " .. D:peer_label(peer))
	end)
	D:wrap(S, "on_peer_left", function(_, peer)
		D:log("peer left: " .. D:peer_label(peer))
	end)
	D:wrap(S, "on_peer_kicked", function(self, peer, peer_id, message_id)
		local why = D.KICK_MESSAGES[message_id] or tostring(message_id)
		if peer == try(self, "local_peer") then
			D:incident(nil, "You were removed from the session: " .. why)
			return
		end
		D:log(string.format("peer kicked: %s (%s)", D:peer_label(peer), why))
	end)
	D:wrap(S, "steam_disconnected", function()
		D:incident(nil, "Steam disconnected")
	end)
	D:wrap(S, "prepare_to_close", function()
		D:log("session: closing" .. D:stack())
	end)
	D:wrap(S, "_load_level", function(_, level_name)
		D:log("loading level " .. tostring(level_name))
	end)
	D:wrap(S, "_load_lobby", function()
		D:log("loading lobby")
	end)
	D:wrap(S, "on_load_complete", function(_, simulation)
		D:log("load complete" .. (simulation and " (simulation)" or ""))
	end)
	D:wrap(S, "on_peer_entered_lobby", function(_, peer)
		D:log("peer entered lobby: " .. D:peer_label(peer))
	end)
	D:wrap(S, "on_peer_sync_complete", function(_, peer)
		D:log("peer sync complete: " .. D:peer_label(peer))
	end)
	D:wrap(S, "on_peer_outfit_loaded", function(_, peer)
		local t = peer._netdiag_outfit_t
		D:log(string.format("outfit loaded: %s%s", D:peer_label(peer), t and string.format(" (%ss)", os.time() - t) or ""))
	end)
	D:wrap(S, "add_peer", function(_, name, rpc, in_lobby, loading, synched, id, character, user_id, account_type_str, account_id)
		D:log(string.format("p2p: add peer %s:%s (%s %s, user %s) with %s", tostring(id), tostring(name), tostring(account_type_str),
			tostring(account_id), tostring(user_id), D.rpc_desc(rpc)))
	end)
	-- Clients confirm a connection to the host as soon as a connection object exists, before any packet.
	D:wrap(S, "chk_send_connection_established", function(self, name, user_id, peer)
		peer = peer or try(self, "peer_by_user_id", user_id)
		if not peer then
			D:log("p2p: cannot confirm connection to " .. tostring(name) .. " yet: no peer")
		elseif not try(peer, "rpc") then
			D:log("p2p: cannot confirm connection to " .. D:peer_label(peer) .. " yet: no connection object")
		end
	end)
	D:wrap(S, "on_drop_in_pause_request_received", function(_, peer_id, nickname, state)
		D:log(string.format("drop-in pause: peer %s %s state=%s", tostring(peer_id), tostring(nickname), tostring(state)))
	end)

elseif script == "lib/network/base/clientnetworksession" then
	local C = ClientNetworkSession

	-- Wrap the result callback: it reports every outcome, including the silent 20s FAILED_CONNECT.
	D:replace(C, "request_join_host", function(orig)
		return function(self, host_rpc, is_invite, result_cb, ...)
			Global.netdiag.join_t = os.time()
			Global.netdiag.own_outfit_head = nil
			D:log(string.format("join request sent to host %s (invite=%s)", tostring(try(host_rpc, "ip_at_index", 0)), tostring(is_invite)))
			if type(result_cb) == "function" then
				local cb = result_cb
				result_cb = function(res, level_index, ...)
					local ok, err = pcall(D.on_join_result, D, res, level_index)
					if not ok then
						D:internal_error("join result", err)
					end
					return cb(res, level_index, ...)
				end
			end
			return orig(self, host_rpc, is_invite, result_cb, ...)
		end
	end)
	D:wrap(C, "on_join_request_timed_out", function()
		D:log("join request timed out (host left or connection lost before the join finished)")
	end)
	D:wrap(C, "on_join_request_cancelled", function()
		D:log("join request cancelled")
	end)
	D:wrap(C, "notify_host_when_outfits_loaded", function(_, request_id, outfit_versions_str)
		Global.netdiag.outfit_req_t = os.time()
		D:log(string.format("host asks to be told when outfits are loaded (request %s, versions %s)", tostring(request_id), tostring(outfit_versions_str)), true)
	end)

	-- The host introduces every other client with peer_handshake. We only open a connection to them
	-- when the host link's protocol equals our matchmaking protocol; otherwise we wait for them.
	D:replace(C, "peer_handshake", function(orig)
		return function(self, ...)
			local peer_id = select(2, ...)
			local existed = type(self._peers) == "table" and self._peers[peer_id] ~= nil
			local results = { orig(self, ...) }
			local ok, err = pcall(D.on_peer_handshake, D, self, existed, ...)
			if not ok then
				D:internal_error("peer_handshake", err)
			end
			return unpack(results)
		end
	end)
	D:wrap(C, "on_peer_requested_info", function(self, peer_id)
		local p = type(self._peers) == "table" and self._peers[peer_id]
		D:log(string.format("p2p: host asks us to exchange info with %s (%s)", p and D:peer_label(p) or tostring(peer_id), D.rpc_desc(p and try(p, "rpc"))))
	end)

	function D:on_peer_handshake(s, existed, name, peer_id, user_id, account_type_str, account_id, in_lobby, loading, synched)
		local p = type(s._peers) == "table" and s._peers[peer_id]
		local rpc = p and try(p, "rpc")
		local mm = select(2, pcall(function() return SystemInfo:matchmaking_protocol() end))
		local result
		if existed then
			result = "already known"
		elseif rpc then
			result = "opened connection: " .. self.rpc_desc(rpc)
		else
			result = string.format("NO connection opened by us: host link protocol %s != matchmaking protocol %s", tostring(s._server_protocol), tostring(mm))
		end
		self:log(string.format("p2p: host introduced %s (peer %s, %s %s, user %s, in_lobby=%s loading=%s synched=%s) -> %s",
			tostring(name), tostring(peer_id), tostring(account_type_str), tostring(account_id), tostring(user_id),
			tostring(in_lobby), tostring(loading), tostring(synched), result))
	end

	function D:on_join_result(res, level_index)
		local G = Global.netdiag
		local took = G.join_t and (os.time() - G.join_t) or "?"
		G.join_t = nil
		if res == "JOINED_LOBBY" or res == "JOINED_GAME" then
			local level = level_index and tweak_data and tweak_data.levels and try(tweak_data.levels, "get_level_name_from_index", level_index)
			self:log(string.format("join result: %s after %ss%s", res, took, level and (" (level " .. tostring(level) .. ")") or ""))
			local s = managers.network and try(managers.network, "session")
			self:log(string.format("p2p: host link %s, server protocol %s | %s", self.rpc_desc(s and try(try(s, "server_peer"), "rpc")),
				tostring(s and s._server_protocol), self:environment()))
		else
			self:incident(nil, string.format("Join failed: %s after %ss", tostring(res), took))
		end
	end

elseif script == "lib/network/base/hostnetworksession" then
	local H = HostNetworkSession

	D:wrap(H, "on_join_request_received", function(_, peer_name, peer_account_id, peer_account_type_str)
		D:log(string.format("join request from %s (%s %s)", tostring(peer_name), tostring(peer_account_type_str), tostring(peer_account_id)))
	end)
	D:wrap(H, "set_state", function(self, name)
		D:log(string.format("host session state %s -> %s", tostring(self._state_name), tostring(name)))
	end)
	D:wrap(H, "on_dead_connection_reported", function(_, reporter_peer_id, other_peer_id)
		D:log(string.format("peer %s reports dead connection to peer %s", tostring(reporter_peer_id), tostring(other_peer_id)))
	end)
	D:wrap(H, "on_peer_connection_established", function(_, sender_peer, introduced_peer_id)
		D:log(string.format("host: %s reports a connection to peer %s", D:peer_label(sender_peer), tostring(introduced_peer_id)))
	end)
	D:wrap(H, "on_peer_finished_loading_outfit", function(_, peer, request_id, outfit_versions_str)
		D:log(string.format("peer %s finished loading outfits (request %s, versions %s)", D:peer_label(peer), tostring(request_id), tostring(outfit_versions_str)))
	end)

elseif script == "lib/network/base/handlers/connectionnetworkhandler" then
	for name, quiet in pairs(D.RPC) do
		D:wrap(ConnectionNetworkHandler, name, function(_, ...)
			D:on_rpc_in(name, quiet, ...)
		end)
	end

elseif script == "lib/network/matchmaking/networkmatchmakingsteam" then
	local M = NetworkMatchMakingSTEAM

	D:wrap(M, "join_server_with_check", function(_, room_id, is_invite)
		D._checking_room = room_id
		D:log(string.format("lobby: checking room %s (invite=%s)", tostring(room_id), tostring(is_invite)))
	end)
	-- Also runs for every lobby during Crime.net searches: only log the one being joined.
	D:wrap(M, "is_server_ok", function(_, friends_only, room, attributes_list)
		if type(room) == "table" and room.room_id ~= nil and room.room_id == D._checking_room then
			D._checking_room = nil
			D:log("lobby: listing says " .. D:describe_lobby(room, attributes_list))
		end
	end)
	D:wrap(M, "join_server", function(_, room_id, skip_dialog, quickplay, is_invite)
		D:log(string.format("lobby: joining room %s (quickplay=%s invite=%s)", tostring(room_id), tostring(quickplay), tostring(is_invite)))
	end)
	D:wrap(M, "leave_game", function()
		D:log("lobby: leave" .. D:stack())
	end)
	D:wrap(M, "destroy_game", function()
		D:log("lobby: destroy game")
	end)
	D:wrap(M, "from_host_lobby_re_opened", function(_, status)
		D:log("lobby: host re-opened lobby, status=" .. tostring(status))
	end)
	-- join_server_with_check fails silently in two places before any connection: the lobby was not
	-- found, or it lacks our build key (host on another game version). Log what the lookup returned.
	local ok, mt = pcall(getmetatable, DistributionMatchmaking)
	local index = ok and type(mt) == "table" and type(mt.__index) == "table" and mt.__index
	if index then
		D:replace(index, "lobby_from_id", function(orig)
			return function(dm, room_id, flag, cb, ...)
				if type(cb) == "function" then
					local inner = cb
					cb = function(lobby, ...)
						local ok2, err = pcall(D.on_lobby_lookup, D, dm, room_id, lobby)
						if not ok2 then
							D:internal_error("lobby lookup", err)
						end
						return inner(lobby, ...)
					end
				end
				return orig(dm, room_id, flag, cb, ...)
			end
		end)
	end

	-- Steam's answer to joining the lobby itself (before any contact with the host). join_server only
	-- shows "Failed joining game" for anything but "success"; the result string is never logged.
	local function wrap_join_lobby(tbl, label)
		D:replace(tbl, "join_lobby", function(orig)
			return function(obj, room_id, cb, ...)
				if type(cb) == "function" then
					local inner = cb
					cb = function(result, ...)
						pcall(D.log, D, string.format("lobby: %s join_lobby result for room %s: %s", label, tostring(room_id), tostring(result)))
						return inner(result, ...)
					end
				end
				return orig(obj, room_id, cb, ...)
			end
		end)
	end
	if type(Steam) == "table" then
		wrap_join_lobby(Steam, "Steam")
	end
	if index then
		wrap_join_lobby(index, "Distribution")
	end

	function D:on_lobby_lookup(dm, room_id, lobby)
		if not lobby then
			self:log(string.format("lobby: lookup of room %s returned NOTHING (lobby gone, private, or not visible) | logged_on=%s",
				tostring(room_id), tostring(try(dm, "logged_on"))))
			return
		end
		local key = NetworkMatchMakingSTEAM._BUILD_SEARCH_INTEREST_KEY
		local function kv(k)
			return tostring(k and try(lobby, "key_value", k))
		end
		self:log(string.format("lobby: lookup of room %s found it: owner %s, state %s, players %s, our build key %s = %s%s",
			tostring(room_id), kv("owner_name"), kv("state"), kv("num_players"), tostring(key), kv(key),
			(kv(key) == "value_missing") and " -> VERSION MISMATCH: host is on a different game build" or ""))
	end

	-- Plain functions (no self). Passed to Steam as lobby callbacks at join time, after this wrap.
	D:wrap(M, "_on_memberstatus_change", function(memberstatus)
		D:log("lobby: member status " .. tostring(memberstatus))
	end)
end
