local oo            = require("loop.simple")
local pcall         = pcall
local AppletMeta    = require("jive.AppletMeta")
local Timer         = require("jive.ui.Timer")
local appletManager = appletManager

module(...)
oo.class(_M, AppletMeta)

function jiveVersion(meta)
	return 1, 1
end

function defaultSettings(meta)
	return { slumreSatt = 0 }
end

function registerApplet(meta)
	meta:registerService("vekkerRinger")
end

function configureApplet(meta)
	Timer(9000, function()
		pcall(function() appletManager:loadApplet("Vekkerskjerm"):start() end)
	end, true):start()
end
