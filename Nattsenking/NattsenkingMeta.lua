local oo            = require("loop.simple")
local pcall         = pcall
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
	return { paa = 1, fra = 1380, til = 390, nivaa = 10, skjerm = "Clock:openDetailedClockBlack" }   -- 23:00 til 06:30, lysstyrke 10
end

function registerApplet(meta)
	meta:registerService("nattskjermNaa")
	jiveMain:addItem(meta:menuItem('nattsenking', 'screenSettings', 'NATT_TITLE',
		function(applet, ...) applet:openSettings(...) end))
end

function configureApplet(meta)
	Timer(8000, function()
		pcall(function() appletManager:loadApplet("Nattsenking"):start() end)
	end, true):start()
end
