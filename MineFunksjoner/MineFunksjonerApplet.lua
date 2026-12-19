--[[ English overview: My Features Hub (MineFunksjonerApplet)
     Top-level Settings entry aggregating TRM apps, tile/alarm settings, weather, photo
     frame, night dimming, and the 5-second Home-hold menu unlock flow. --]]

--[[
Mine funksjoner (TRM 2.0) - øverst under Innstillinger; samler TRM-appene
(NRK Radio, Storytel, Pocket Casts, Roon, Spiller nå) og innstillingene for
fliser, vekkerklokke, Yr-vær, bilderamme og nattsenking.
--]]
local pcall, tonumber, tostring = pcall, tonumber, tostring

local oo            = require("loop.simple")
local Applet        = require("jive.Applet")
local Framework     = require("jive.ui.Framework")
local SimpleMenu    = require("jive.ui.SimpleMenu")
local Textarea      = require("jive.ui.Textarea")
local Window        = require("jive.ui.Window")

local appletManager = appletManager
local jiveMain      = jiveMain

module(..., Framework.constants)
oo.class(_M, Applet)

local function _melding(self, tittel)
	local w = Window("text_list", tittel)
	w:addWidget(Textarea("text", tostring(self:string("MINEFUNK_FEIL"))))
	self:tieAndShowWindow(w)
end

local function _valg(self, tekst, applet, funksjon, arg)
	return {
		text = self:string(tekst), sound = "WINDOWSHOW",
		callback = function(event, menuItem)
			local ok, err = pcall(function()
				local a = appletManager:loadApplet(applet)
				a[funksjon](a, arg or menuItem)
			end)
			if not ok then
				log:error("MineFunksjoner: ", applet, " ", tostring(err))
				_melding(self, menuItem.text)
			end
			return EVENT_CONSUME
		end,
	}
end

function openMenu(self, menuItem)
	local window = Window("text_list", self:string("MINEFUNK_NAVN"), "settingstitle")
	local menu = SimpleMenu("menu", {
		_valg(self, "MINEFUNK_NRK",        "TrmApp",        "openNrkApp"),
		_valg(self, "MINEFUNK_POCKET",     "TrmApp",        "openPocketApp"),
		_valg(self, "MINEFUNK_NP",         "TrmApp",        "openNowPlaying"),
		_valg(self, "MINEFUNK_ROON",       "TrmApp",        "openRoonMode"),
		_valg(self, "MINEFUNK_FLISER",     "TileFavorites", "openSettings"),
		{
			text = self:string("MINEFUNK_ALARM"), sound = "WINDOWSHOW",
			callback = function(event, item)
				local m = jiveMain:getMenuTable()["settingsAlarm"]
				if m and m.callback then
					m.callback(nil, nil, true)
				else
					_melding(self, item.text)
				end
				return EVENT_CONSUME
			end,
		},
		_valg(self, "MINEFUNK_STEDER",     "YrWeather",     "openSettings"),
		_valg(self, "MINEFUNK_TID",        "Bilderamme",    "openSettings"),
		_valg(self, "MINEFUNK_NATT",       "Nattsenking",   "openSettings"),
		_valg(self, "MINEFUNK_SKJERM",     "ScreenSavers",  "openSettings"),
		_valg(self, "MINEFUNK_VIS_YR",     "YrWeather",     "openScreensaver"),
		_valg(self, "MINEFUNK_VIS_BILDER", "Bilderamme",    "openScreensaver"),
	})
	-- Hjemmeforbindelse øverst: «Hjemmeforbindelse: Hjemme / Via internett / Ingen kontakt / Av»
	local ok, hjem = pcall(function() return appletManager:callService("hjemStatusTekst") end)
	if ok and hjem then
		menu:insertItem({
			text = hjem, sound = "WINDOWSHOW",
			callback = function()
				pcall(function() appletManager:callService("hjemOpen") end)
				return EVENT_CONSUME
			end,
		}, 1)
	end
	-- Storytel vises bare når serveren har tjenesten. Siste svar huskes, så menyen er klar med en gang.
	local st = self:getSettings()
	local plass = (ok and hjem) and 3 or 2      -- rett etter NRK Radio
	local valg, vist = _valg(self, "MINEFUNK_STORYTEL", "TrmApp", "openStorytelApp"), false
	local function visStorytel(paa)
		if paa and not vist then menu:insertItem(valg, plass) end
		if vist and not paa then menu:removeItem(valg) end
		vist = paa
	end
	visStorytel(st and st.har_storytel and true or false)
	pcall(function()
		appletManager:loadApplet("TrmApp"):_rpc({ "can", "trm", "st_books", "?" }, function(d)
			if not d or d._can == nil then return end      -- ikke svar: behold det som vises
			local har = tonumber(d._can) == 1
			visStorytel(har)
			if st and (st.har_storytel and true or false) ~= har then
				st.har_storytel = har
				self:storeSettings()
			end
		end, false)
	end)
	window:addWidget(menu)
	self:tieAndShowWindow(window)
	return window
end
