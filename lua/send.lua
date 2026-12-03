-- "Send logs": bundle the most recent session logs into one text file and open a folder window with
-- it selected, so it can be dragged straight into Discord. Triggered by typing !netlogs (or /netlogs)
-- in chat, which is never sent to the lobby, or by the "Send logs" keybind. Still observe-only: it
-- only reads the logs and writes one file in this mod's folder.

if not _G.NetDiag then
	dofile(ModPath .. "lua/core.lua")
end

local D = NetDiag

if not D.send_bundle then
	D.SEND_MAX_BYTES = 9 * 1024 * 1024 -- Discord's free upload limit is 10 MB
	D.SEND_MAX_SESSIONS = 6
	D.SEND_FILE = "PD2 network logs.txt"

	local function say(text)
		log("[NetDiag] " .. text)
		pcall(function()
			managers.chat:_receive_message(ChatManager.GAME or 1, "NetDiag", text, Color(1, 0.3, 0.6, 0.9))
		end)
	end

	local function utc_offset()
		local now = os.time()
		local l, u = os.date("*t", now), os.date("!*t", now)
		u.isdst = l.isdst
		local mins = math.floor(os.difftime(os.time(l), os.time(u)) / 60 + 0.5)
		local sign = mins < 0 and "-" or "+"
		mins = math.abs(mins)
		return string.format("UTC%s%02d:%02d", sign, math.floor(mins / 60), mins % 60)
	end

	local function steam_name()
		local ok, name = pcall(function()
			return managers.network.account:username()
		end)
		return ok and name and tostring(name) or "?"
	end

	function D:send_bundle()
		local ok, files = pcall(file.GetFiles, self._log_dir)
		if not ok or type(files) ~= "table" then
			say("Could not list " .. self._log_dir)
			return
		end
		local logs = {}
		for _, name in pairs(files) do
			if type(name) == "string" and name:match("%.log$") then
				logs[#logs + 1] = name
			end
		end
		table.sort(logs, function(a, b)
			return a > b
		end)

		-- Newest first, until the size or session cap. EOS P2P Logger files (*_eos.log, same
		-- timestamp naming) ride along with their session and don't count toward the cap.
		local parts, total, sessions = {}, 0, 0
		for _, name in ipairs(logs) do
			local is_eos = name:match("_eos%.log$") ~= nil
			if not is_eos and sessions >= self.SEND_MAX_SESSIONS then
				break
			end
			if not is_eos then
				sessions = sessions + 1
			end
			local f = io.open(self._log_dir .. name, "rb")
			if f then
				local text = f:read("*a") or ""
				f:close()
				if total + #text > self.SEND_MAX_BYTES then
					if #parts > 0 then
						break
					end
					text = "[start cut to fit the upload limit]\n" .. text:sub(-self.SEND_MAX_BYTES)
				end
				parts[#parts + 1] = "\n==================== " .. name .. " ====================\n" .. text
				total = total + #text
			end
		end
		if #parts == 0 then
			say("No logs yet: play a session first.")
			return
		end

		local header = string.format("Network Diagnostics logs from %s, bundled %s (%s), %d file(s), newest first. Times in each log are this PC's local time.\n",
			steam_name(), os.date("%Y-%m-%d %H:%M:%S"), utc_offset(), #parts)
		local path = self._path .. self.SEND_FILE
		local f = io.open(path, "wb")
		if not f then
			say("Could not write " .. path)
			return
		end
		f:write(header, table.concat(parts))
		f:close()

		-- Explorer wants a full Windows path; the mod path is usually relative to the game folder,
		-- which is cmd's current directory (%CD%) for os.execute.
		local win = path:gsub("/", "\\")
		if not win:match("^%a:") then
			win = "%CD%\\" .. win
		end
		pcall(os.execute, 'start "" explorer /select,"' .. win .. '"')

		say(string.format("Saved \"%s\" (%d file(s), %.1f MB). A folder window opened with it selected: drag it into Discord. (It's in mods/Network Diagnostics/ if the window didn't show.)",
			self.SEND_FILE, #parts, total / 1048576))
	end
end

-- Chat command: never sent to the lobby. ChatCommands' "/" prefix is avoided by also accepting "!".
if RequiredScript == "lib/managers/chatmanager" and ChatManager and not ChatManager._netdiag_send_hooked then
	ChatManager._netdiag_send_hooked = true
	local orig = ChatManager.send_message
	function ChatManager:send_message(channel_id, sender, message, ...)
		if type(message) == "string" and message:lower():match("^%s*[!/]netlogs%s*$") then
			local ok, err = pcall(D.send_bundle, D)
			if not ok then
				log("[NetDiag] send logs failed: " .. tostring(err))
			end
			return
		end
		return orig(self, channel_id, sender, message, ...)
	end
end
