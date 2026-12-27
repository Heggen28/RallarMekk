--[[ English overview: Squeezebox Radio Lock Meta (RadioLockMeta)
     Loads RadioLock at boot on Squeezebox Radio (baby) to restrict the home menu to
     NRK Radio, Radio Now Playing, Now Playing, and Wireless Networks, with 6 fixed presets. --]]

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
		unlockHoldMs = 5000,
		use24hClock  = true,
		presets = {
			[1] = { name = "NRK P1 Buskerud",    url = "trmnrk://live/p1_buskerud" },
			[2] = { name = "NRK P2",             url = "trmnrk://live/p2" },
			[3] = { name = "NRK Alltid Nyheter", url = "trmnrk://live/alltid_nyheter" },
			[4] = { name = "NRK Radio Super",    url = "trmnrk://live/radio_super" },
			[5] = { name = "Vinyl",              url = "https://live-bauerno.sharp-stream.com/vinyl_no_mp3" },
			[6] = { name = "Radio Rock",         url = "https://live-bauerno.sharp-stream.com/radiorock_no_mp3" },
		},
	}
end


function registerApplet(meta)
	meta:registerService("radioLockIsLocked")
end


function configureApplet(meta)
	-- Always load at startup so locked mode is active immediately on boot
	appletManager:loadApplet("RadioLock")
end
