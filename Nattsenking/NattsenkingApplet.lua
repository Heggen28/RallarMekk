--[[ English overview: Night Dimming (NattsenkingApplet)
     Scheduled low-brightness display dimming on Squeezebox Touch with instant 10-second
     wake-on-touch while leaving daytime SqueezePlay brightness preferences untouched. --]]

--[[
Nattsenking - demper skjermen om natten (vanligvis 23:00-06:30).
Trykk på skjermen gir vanlig lysstyrke i ti sekunder. Alt velges på Touch-en.
Touch-ens egen lysstyring gjør alt ellers; vi skriver bare et lavere lys
til skjermen om natten og lar det Touch-en selv har valgt, stå urørt.
--]]
local ipairs, pairs, pcall, tonumber, tostring, type = ipairs, pairs, pcall, tonumber, tostring, type

local io            = require("io")
local math          = require("math")
local oo            = require("loop.simple")
local os            = require("os")
local string        = require("string")
local table         = require("table")

local Applet        = require("jive.Applet")
local Checkbox      = require("jive.ui.Checkbox")
local Framework     = require("jive.ui.Framework")
local RadioButton   = require("jive.ui.RadioButton")
local RadioGroup    = require("jive.ui.RadioGroup")
local SimpleMenu    = require("jive.ui.SimpleMenu")
local Timer         = require("jive.ui.Timer")
local Window        = require("jive.ui.Window")

local appletManager = appletManager

module(..., Framework.constants)
oo.class(_M, Applet)

local LYS  = "/sys/class/backlight/mxc_ipu_bl.0/brightness"
local VAAK = 10000   -- ms med vanlig lys etter et trykk
local KLOKKE  = "Clock:openDetailedClockBlack"   -- Digital Clock (Black)
local NIVAAER = { 1, 3, 5, 10, 20, 30 }

local function _kl(m) return string.format("%02d:%02d", math.floor(m / 60), m % 60) end

-- er det natt nå? Nei så lenge klokka ikke er stilt.
function _natt(self)
	local s = self:getSettings()
	if (tonumber(s["paa"]) or 0) ~= 1 then return false end
	local t = os.date("*t")
	if t.year < 2020 then return false end
	local naa, fra, til = t.hour * 60 + t.min, tonumber(s["fra"]) or 1380, tonumber(s["til"]) or 390
	if fra == til then return false end
	if fra < til then return naa >= fra and naa < til end
	return naa >= fra or naa < til
end

function _dempes(self)
	-- vekkerklokka skal synes
	local ok, ringer = pcall(appletManager.callService, appletManager, "vekkerRinger")
	if ok and ringer == true then return false end
	if self.sistTrykk and Framework:getTicks() - self.sistTrykk < VAAK then return false end
	return self:_natt()
end

-- skjermspareren som skal vises om natten, eller nil
function _nattskjerm(self)
	if not self.sparere or not self:_natt() then return nil end
	local k = self:getSettings()["skjerm"] or KLOKKE
	if k ~= "" and self.sparere.screensavers[k] then return k end
end

-- brukes av flisene, som ellers holder skjermspareren unna mens musikk spiller
function nattskjermNaa(self)
	local ok, k = pcall(self._nattskjerm, self)
	return ok and k ~= nil
end

-- om natten svarer skjermsparerne med nattskjermen, både spiller, stoppet og av.
-- Valgene på Touch-en endres ikke.
function _startSkjerm(self)
	local ss = appletManager:loadApplet("ScreenSavers")
	if not ss or type(ss._getDefaultScreensaver) ~= "function" or type(ss._getOffScreensaver) ~= "function" then return end
	self.sparere = ss
	for _, navn in ipairs({ "_getDefaultScreensaver", "_getOffScreensaver" }) do
		local vanlig = ss[navn]
		ss[navn] = function(a, ...)
			local ok, k = pcall(self._nattskjerm, self)
			if ok and k then return k end
			return vanlig(a, ...)
		end
	end
	-- bytt med en gang natten starter eller slutter, hvis en skjermsparer vises
	self.sistSkjerm = self:_nattskjerm()
	self.skjermTimer = Timer(20000, function()
		local ok, err = pcall(function()
			local k = self:_nattskjerm()
			if k == self.sistSkjerm then return end
			self.sistSkjerm = k
			local gamle = ss.active
			if not gamle or #gamle == 0 then return end
			ss.active = {}
			ss:_activate(nil)
			-- _deactivate nullstiller hva den nye skjermspareren slipper gjennom. Når Touch-en er av,
			-- skal trykk gå til skjermspareren (bla i bilderammen) og ikke vekke spilleren, så ta vare på
			-- den nye skjermsparerens valg og legg dem tilbake etterpå.
			local rulle, handlinger, mus = ss.scrollAllowed, ss.ssAllowedActions, ss.mouseAllowed
			for _, w in ipairs(gamle) do ss:_deactivate(w, ss.demoScreensaver) end
			ss:_setSSAllowedActions(rulle, handlinger, mus)
		end)
		if not ok then log:error("Nattsenking: ", tostring(err)) end
	end)
	self.skjermTimer:start()
end

function start(self)
	if self.startet then return end
	local lys = appletManager:loadApplet("SqueezeboxFab4")
	if not lys or type(lys.setBrightness) ~= "function" then return end
	self.startet = true
	local ok, err = pcall(self._startSkjerm, self)
	if not ok then log:error("Nattsenking: ", tostring(err)) end
	local vanlig = lys.setBrightness

	lys.setBrightness = function(a, level)
		-- av (0) og ukjente verdier går alltid til Touch-ens egen styring
		local ok, dempet = pcall(function()
			if level == nil or level == "off" or level == 0 or not self:_dempes() then return false end
			local v = level == "on" and a.brightPrev or level
			if type(v) ~= "number" then return false end
			local nivaa = math.min(tonumber(self:getSettings()["nivaa"]) or 10, v)
			local f = io.open(LYS, "w")
			if not f then return false end
			f:write(tostring(math.ceil(math.pow(nivaa / 100, 1.38) * 255)))
			f:close()
			a.brightPrev, a.lcdBrightness = v, v
			return true
		end)
		if not (ok and dempet) then return vanlig(a, level) end
	end

	-- trykk og fjernkontroll vekker lyset
	Framework:addListener(ACTION | EVENT_SCROLL | EVENT_MOUSE_ALL | EVENT_MOTION | EVENT_IR_ALL,
		function(event)
			pcall(function()
				if (event:getType() & EVENT_IR_ALL) > 0 and not Framework:isValidIRCode(event) then return end
				local var = self:_dempes()
				self.sistTrykk = Framework:getTicks()
				if var and lys:getBrightness() ~= 0 then lys:setBrightness(lys:getBrightness()) end
			end)
			return EVENT_UNUSED
		end, true)
end

function _lagre(self, navn, verdi)
	self:getSettings()[navn] = verdi
	self:storeSettings()
end

function _liste(self, tittel, navn, verdier, tekst, standard)
	local naa = tonumber(self:getSettings()[navn]) or standard
	local group, valg, nr = RadioGroup(), {}, 1
	for i, v in ipairs(verdier) do
		if v == naa then nr = i end
		valg[i] = { text = tekst(v), style = 'item_choice',
			check = RadioButton("radio", group, function() self:_lagre(navn, v) end, v == naa) }
	end
	local menu = SimpleMenu("menu", valg)
	menu:setSelectedIndex(nr)
	local window = Window("text_list", self:string(tittel), 'settingstitle')
	window:addWidget(menu)
	self:tieAndShowWindow(window)
end

function _velgSkjerm(self)
	local naa = self:getSettings()["skjerm"] or KLOKKE
	local ss = self.sparere or appletManager:loadApplet("ScreenSavers")
	local liste = { { tekst = tostring(self:string("NATT_SOM_ELLERS")), k = "" } }
	for k, s in pairs(ss.screensavers) do
		-- flisene kan ikke vises når Touch-en er av
		if s.applet and s.applet ~= "TileFavorites" and s.applet ~= "NowPlaying" then
			liste[#liste + 1] = { tekst = tostring(s.displayName), k = k }
		end
	end
	table.sort(liste, function(a, b)
		if (a.k == "") ~= (b.k == "") then return a.k == "" end
		return a.tekst < b.tekst
	end)
	local group, valg, nr = RadioGroup(), {}, 1
	for i, v in ipairs(liste) do
		if v.k == naa then nr = i end
		valg[i] = { text = v.tekst, style = 'item_choice',
			check = RadioButton("radio", group, function() self:_lagre("skjerm", v.k) end, v.k == naa) }
	end
	local menu = SimpleMenu("menu", valg)
	menu:setSelectedIndex(nr)
	local window = Window("text_list", self:string("NATT_SKJERM"), 'settingstitle')
	window:addWidget(menu)
	self:tieAndShowWindow(window)
end

function openSettings(self)
	local tider = {}
	for m = 0, 1410, 30 do tider[#tider + 1] = m end
	local window = Window("text_list", self:string("NATT_TITLE"), 'settingstitle')
	window:addWidget(SimpleMenu("menu", {
		{ text = self:string("NATT_PAA"), style = 'item_choice',
		  check = Checkbox("checkbox", function(_, paa) self:_lagre("paa", paa and 1 or 0) end,
			tonumber(self:getSettings()["paa"]) == 1) },
		{ text = self:string("NATT_FRA"), sound = "WINDOWSHOW",
		  callback = function() self:_liste("NATT_FRA", "fra", tider, _kl, 1380); return EVENT_CONSUME end },
		{ text = self:string("NATT_TIL"), sound = "WINDOWSHOW",
		  callback = function() self:_liste("NATT_TIL", "til", tider, _kl, 390); return EVENT_CONSUME end },
		{ text = self:string("NATT_NIVAA"), sound = "WINDOWSHOW",
		  callback = function()
			self:_liste("NATT_NIVAA", "nivaa", NIVAAER, function(v) return v .. " %" end, 10)
			return EVENT_CONSUME
		  end },
		{ text = self:string("NATT_SKJERM"), sound = "WINDOWSHOW",
		  callback = function() self:_velgSkjerm(); return EVENT_CONSUME end },
	}))
	self:tieAndShowWindow(window)
	return window
end

-- må bli liggende, ellers stopper dempingen når innstillingene lukkes
function free(self)
	return false
end
