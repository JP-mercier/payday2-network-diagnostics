dofile(ModPath .. "lua/send.lua")

local ok, err = pcall(NetDiag.send_bundle, NetDiag)
if not ok then
	log("[NetDiag] send logs failed: " .. tostring(err))
end
