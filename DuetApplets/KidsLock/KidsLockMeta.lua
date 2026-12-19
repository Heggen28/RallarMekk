local oo            = require("loop.simple")
local AppletMeta    = require("jive.AppletMeta")

local appletManager = appletManager

module(...)
oo.class(_M, AppletMeta)


function jiveVersion(meta)
	return 1, 1
end


function defaultSettings(meta)
	return {
		parentHoldMs     = 5000,
		keyLockHoldMs    = 3000,
		maxVolume        = 75,
		volumeStep       = 5,
		activeSpeakerKey = "skjerm",
	}
end


function registerApplet(meta)
	meta:registerService("kidsLockIsKidsMode")
	meta:registerService("kidsLockIsKeyLocked")
	meta:registerService("kidsLockGetActiveSource")
	meta:registerService("kidsLockSetActiveSource")
	meta:registerService("kidsLockSelectSpeaker")
	meta:registerService("kidsLockGetActiveSpeaker")
end


function configureApplet(meta)
	-- Always load at startup so Barnerom-modus is active immediately
	appletManager:loadApplet("KidsLock")
end
