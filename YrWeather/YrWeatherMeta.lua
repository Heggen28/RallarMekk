local oo            = require("loop.simple")
local AppletMeta    = require("jive.AppletMeta")
local Timer         = require("jive.ui.Timer")
local pcall         = pcall
local appletManager = appletManager

module(...)
oo.class(_M, AppletMeta)

function jiveVersion(self)
	return 1, 1
end

function defaultSettings(self)
	return {}
end

function registerApplet(self)
end

function configureApplet(self)
	appletManager:callService("addScreenSaver", self:string("YRWEATHER_TITLE"),
		"YrWeather", "openScreensaver", self:string("YRWEATHER_STEDER"), "openSettings", 20)

	Timer(15000, function()
		pcall(function() appletManager:loadApplet("YrWeather"):startHenting() end)
	end, true):start()
end
