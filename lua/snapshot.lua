if not _G.NetDiag then
	dofile(ModPath .. "lua/core.lua")
end

-- Always write, even right after an automatic incident.
Global.netdiag.last_incident_t = nil
NetDiag:incident(nil, "Manual snapshot (keybind)")
