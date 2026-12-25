--[[
TouchRallarMekk - samlepakke for RallarMekk på Squeezebox Touch.

Installeres fra Touch-ens Innstillinger > Avansert > Applet-installasjon
(lista kommer fra RallarMekk Touch-brett på Lyrion-serveren).
Pakken har de sju appletene i pakke.tar.gz (installasjonen på Touch-en
krasjer på zip-filer med mapper). Ved første oppstart
etter installasjon kjøres oppsett.sh, som legger dem på plass, tar
sikkerhetskopi og setter skjermsparerne. Deretter starter Touch-en på nytt
én gang. Ingen SSH, ingen MAC-sjekk.
Fjernes pakken i Applet-installasjon, spør MineFunksjoner om appletene også skal bort.
--]]

local oo            = require("loop.simple")
local AppletMeta    = require("jive.AppletMeta")
local Timer         = require("jive.ui.Timer")
local Popup         = require("jive.ui.Popup")
local Icon          = require("jive.ui.Icon")
local Label         = require("jive.ui.Label")
local System        = require("jive.System")
local lfs           = require("lfs")

local io, os, pcall, tostring = io, os, pcall, tostring
local package       = package
local appletManager = appletManager

module(...)
oo.class(_M, AppletMeta)


function jiveVersion(meta)
	return 1, 1
end


function defaultSettings(meta)
	return {}
end


function registerApplet(meta)
end


-- Finn mappa denne appleten ligger i (samme søk som Applet-installasjon bruker)
local function _mappe()
	for dir in package.path:gmatch("([^;]*)%?[^;]*;") do
		local d = dir .. "applets/TouchRallarMekk"
		if lfs.attributes(d .. "/oppsett.sh", "mode") == "file" then
			return d
		end
	end
	local d = System.getUserDir() .. "/applets/TouchRallarMekk"
	if lfs.attributes(d .. "/oppsett.sh", "mode") == "file" then
		return d
	end
end


local function _vis(meta, token)
	local ok, popup = pcall(function()
		local p = Popup("waiting_popup")
		p:addWidget(Icon("icon_connecting"))
		p:addWidget(Label("text", meta:string(token)))
		p:show()
		return p
	end)
	return ok and popup or nil
end


-- Check whether oppsett.log reported insufficient free disk space.
local function _harFeilPlass(loggFil)
	local f = io.open(loggFil, "r")
	if not f then
		return false
	end
	local innhold = f:read("*a") or ""
	f:close()
	return innhold:find("FEIL-PLASS", 1, true) ~= nil
end


function configureApplet(meta)
	local d = _mappe()
	if not d or lfs.attributes(d .. "/pakke.tar.gz", "mode") ~= "file" then
		return   -- allerede satt opp
	end
	if lfs.attributes(d .. "/feil.txt", "mode") then
		return   -- feilet før: ikke prøv igjen før pakken installeres på nytt
	end

	Timer(6000, function()
		local popup = _vis(meta, "TRM_OPPSETT")
		Timer(1500, function()
			local svar = os.execute("sh '" .. d .. "/oppsett.sh' '" .. d .. "' >'" .. d .. "/oppsett.log' 2>&1")
			if svar == 0 and not lfs.attributes(d .. "/pakke.tar.gz", "mode") then
				appletManager:callService("reboot")
				return
			end
			local f = io.open(d .. "/feil.txt", "w")
			if f then
				f:write(tostring(svar), "\n")
				f:close()
			end
			if popup then pcall(function() popup:hide() end) end
			local token = _harFeilPlass(d .. "/oppsett.log") and "TRM_FEIL_PLASS" or "TRM_FEIL"
			local feil = _vis(meta, token)
			if feil then
				Timer(8000, function() pcall(function() feil:hide() end) end, true):start()
			end
		end, true):start()
	end, true):start()
end
