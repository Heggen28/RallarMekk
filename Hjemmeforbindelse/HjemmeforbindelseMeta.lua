--[[
TRM Hjemmeforbindelse: Touch-en finner Lyrion hjemme og borte via en SSH-tunnel.
Skallskriptet hjem.sh holder tunnelen; denne appleten passer på at SqueezePlay bruker den,
og viser status/av-på under Mine funksjoner.
--]]
local pcall         = pcall
local oo            = require("loop.simple")
local AppletMeta    = require("jive.AppletMeta")
local Timer         = require("jive.ui.Timer")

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
	meta:registerService("hjemStatusTekst")
	meta:registerService("hjemOpen")
end

function configureApplet(meta)
	Timer(5000, function()
		pcall(function() appletManager:loadApplet("Hjemmeforbindelse"):_vakt() end)
	end):start()
end
