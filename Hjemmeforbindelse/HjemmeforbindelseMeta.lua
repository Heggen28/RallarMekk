--[[
TRM Hjemmeforbindelse: Touch-en finner Lyrion hjemme og borte via en SSH-tunnel.
Skallskriptet hjem.sh holder tunnelen; denne appleten passer på at SqueezePlay bruker den,
og viser status/av-på under Mine funksjoner.
--]]
local pcall         = pcall
local oo            = require("loop.simple")
local lfs           = require("lfs")
local AppletMeta    = require("jive.AppletMeta")
local Timer         = require("jive.ui.Timer")

local appletManager = appletManager
local jiveMain      = jiveMain

module(...)
oo.class(_M, AppletMeta)

function jiveVersion(meta)
	return 1, 1
end

function defaultSettings(meta)
	return {}
end

function registerApplet(meta)
	meta:registerService("hjemStatusTekst")
	meta:registerService("hjemOpen")
	-- On devices without MineFunksjoner (e.g. Squeezebox Radio), expose under Advanced Settings
	if jiveMain and lfs.attributes("/usr/share/jive/applets/MineFunksjoner", "mode") ~= "directory" then
		jiveMain:addItem(meta:menuItem("appletHjemmeforbindelse", "advancedSettings", "HJEM_TITTEL",
			function(applet, ...) applet:openSettings(...) end, 95))
	end
end

function configureApplet(meta)
	pcall(function() appletManager:loadApplet("Hjemmeforbindelse") end)
	Timer(5000, function()
		pcall(function() appletManager:loadApplet("Hjemmeforbindelse"):_vakt() end)
	end):start()
end
