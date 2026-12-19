--[[
TileFavorites - favoritter som store fliser på Squeezebox Touch.

Meta-fila holdes bevisst minimal: den legger bare til ett punkt
øverst på hjemmemenyen. All logikk ligger i TileFavoritesApplet.lua,
slik at en feil der aldri stopper oppstarten av Touch-en.
--]]

local oo            = require("loop.simple")
local AppletMeta    = require("jive.AppletMeta")

local appletManager = appletManager
local jiveMain      = jiveMain
local pcall, tonumber = pcall, tonumber
local Timer         = require("jive.ui.Timer")
local Framework     = require("jive.ui.Framework")
local Player        = require("jive.slim.Player")
local jiveMainG     = jiveMain


module(..., Framework.constants)
oo.class(_M, AppletMeta)


function jiveVersion(meta)
	return 1, 1
end


function defaultSettings(meta)
	return { alarm = 0, faste = 0, barn = 0 }   -- 1 = vekkerklokkeflis, 1 = faste fliser
end


function registerApplet(meta)
	jiveMain:addItem(meta:menuItem('tileFavorites', 'home', 'TILEFAV_TITLE',
		function(applet, ...) applet:showGrid(...) end,
		1, nil, 'hm_favorites'))
	jiveMain:addItem(meta:menuItem('tileFavSettings', 'screenSettings', 'TILEFAV_SETTINGS',
		function(applet) applet:openSettings() end))
end


-- Første trykk på en skjermsparer skal bare vekke skjermen.
-- Touch-ens ScreenSavers lukker skjermspareren på EVENT_MOUSE_PRESS og sender trykket videre til vinduet
-- under, så en flis eller et menypunkt ble trykket. Her lukkes skjermspareren og resten av trykket
-- (dra, hold, slipp, trykk) slukes. Selve «ned» slippes gjennom, så Nattsenking og skjermtiden ser det.
-- Gjelder bare når Touch-en er på; når den er av, viser Touch-en sitt vanlige påslag-vindu.
local function _skjermsparerAktiv()
	local ss = appletManager:getAppletInstance("ScreenSavers")
	return ss and ss.active and #ss.active > 0
end

local function _slukTrykk()
	local sluk, lukket = false, false
	Framework:addListener(EVENT_MOUSE_DOWN | EVENT_MOUSE_UP | EVENT_MOUSE_PRESS | EVENT_MOUSE_HOLD | EVENT_MOUSE_DRAG,
		function(event)
			local ok, svar = pcall(function()
				local t = event:getType()
				if t == EVENT_MOUSE_DOWN then
					sluk, lukket = false, false
					if jiveMainG:getSoftPowerState() == "on" and _skjermsparerAktiv() then
						sluk = true
						jiveMainG._trmSsLukket = Framework:getTicks()
					end
					return EVENT_UNUSED
				end
				if not sluk then return EVENT_UNUSED end
				if not lukket then
					lukket = true
					appletManager:callService("deactivateScreensaver")
				end
				jiveMainG._trmSsLukket = Framework:getTicks()
				return EVENT_CONSUME
			end)
			if ok and svar then return svar end
			return EVENT_UNUSED
		end, -200)   -- før ScreenSavers (-100)
end

-- kan velges når musikken spiller og når den er stoppet (ikke når Touch-en er av)
function configureApplet(meta)
	pcall(_slukTrykk)
	-- Etter oppstart åpnes flisene av seg selv (alle Touch-er), men bare hvis
	-- hjemmemenyen står alene; har noen åpnet noe annet, får det stå. Prøver til en spiller er valgt.
	local forsok = 0
	local t
	t = Timer(5000, function()
		forsok = forsok + 1
		local ferdig = forsok >= 18
		pcall(function()
			local s = meta:getSettings() or {}
			local stack = Framework.windowStack or {}
			if Player:getCurrentPlayer() then
				ferdig = true
				if tonumber(s["barn"]) == 1 or #stack <= 1 then
					appletManager:loadApplet("TileFavorites"):openScreensaver()
				end
			end
		end)
		if ferdig then t:stop() end
	end)
	Timer(15000, function() t:start() end, true):start()

	appletManager:callService("addScreenSaver", meta:string('TILEFAV_TITLE'),
		"TileFavorites", "openScreensaver", nil, nil, 22, nil, nil, nil, { "whenOff" })
end
