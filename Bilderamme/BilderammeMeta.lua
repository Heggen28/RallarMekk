local oo            = require("loop.simple")
local AppletMeta    = require("jive.AppletMeta")
local appletManager = appletManager

module(...)
oo.class(_M, AppletMeta)

function jiveVersion(self)
	return 1, 1
end

function defaultSettings(self)
	return { sekunder = 0 }   -- 0 = følg Lyrion
end

function registerApplet(self)
end

-- kan velges både når musikken spiller, når den er stoppet og når Touch-en er av
function configureApplet(self)
	appletManager:callService("addScreenSaver", self:string("BILDERAMME_TITLE"),
		"Bilderamme", "openScreensaver", self:string("BILDERAMME_TID"), "openSettings", 21)
end
