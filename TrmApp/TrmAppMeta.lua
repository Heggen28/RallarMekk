--[[
TrmAppMeta - Registrerer TRM 2.0-appene (NRK Radio, Storytel, Pocket Casts,
Roon-bytte og TRM Spiller nå med 2-trinns presisjonssøk) på Squeezebox Touch.
--]]

local oo            = require("loop.simple")
local AppletMeta    = require("jive.AppletMeta")
local Timer         = require("jive.ui.Timer")
local pcall, getmetatable, rawget, error, type = pcall, getmetatable, rawget, error, type
local Player        = require("jive.slim.Player")

local appletManager = appletManager
local jiveMain      = jiveMain

module(...)
oo.class(_M, AppletMeta)

function jiveVersion(meta)
	return 1, 1
end

function defaultSettings(meta)
	return { lyrion_ip = "", roon_ip = "" }
end

function registerApplet(meta)
	meta:registerService("trmOpenApp")
	meta:registerService("trmOpenNowPlaying")
	meta:registerService("trmStartLyrion")
end

-- Roon bare når den er valgt: Touch-en starter alltid mot Lyrion, og hvis den havner på Roon
-- uten at Roon er valgt (f.eks. etter en omstart av Lyrion), kobles den tilbake innen et minutt.
function configureApplet(meta)
	Timer(8000, function()
		pcall(function() appletManager:callService("trmStartLyrion", true) end)
	end, true):start()
	Timer(60000, function()
		pcall(function() appletManager:callService("trmStartLyrion", false) end)
	end):start()

	-- Fjernkontroll: når Touch-en slås av mens den styrer en annen spiller, skal den andre
	-- spilleren fortsette. Spiller Touch-en selv, slås den av som før.
	pcall(function()
		-- Av/på-tasten kaller klassen (JiveMain:togglePower), så funksjonen byttes på klassen
		local klasse = getmetatable(jiveMain)
		local vanlig = klasse and rawget(klasse, "setSoftPowerState")
		if type(vanlig) ~= "function" then return end
		klasse.setSoftPowerState = function(self, tilstand, fraServer)
			local cp = (tilstand == "off" and not fraServer) and Player:getCurrentPlayer() or nil
			if cp and not cp:isLocal() then
				cp.setPower = function() end        -- bare for denne ene avslåingen
				local ok, err = pcall(vanlig, self, tilstand, fraServer)
				cp.setPower = nil                   -- tilbake til klassens egen setPower
				if not ok then error(err) end
				return
			end
			return vanlig(self, tilstand, fraServer)
		end
	end)
end
