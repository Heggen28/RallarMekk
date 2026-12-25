--[[ English overview: Yr Weather Screensaver (YrWeatherApplet)
     Clock, current conditions, and 6-hour/6-day forecast screensaver for Squeezebox Touch,
     fetching cached MET Norway data from LMS plugin YrVaer (zero player TLS). --]]

--[[
YrWeather - skjermsparer: klokke, været nå og 6 dagers varsel.
Værdata fra MET Norway / Yr (CC BY 4.0). Hentes én gang i timen.
--]]
local ipairs, pairs, pcall, tonumber, tostring, type = ipairs, pairs, pcall, tonumber, tostring, type

local oo            = require("loop.simple")
local math          = require("math")
local os            = require("os")
local string        = require("string")
local table         = require("table")

local Applet        = require("jive.Applet")
local Canvas        = require("jive.ui.Canvas")
local Checkbox      = require("jive.ui.Checkbox")
local Font          = require("jive.ui.Font")
local Framework     = require("jive.ui.Framework")
local SimpleMenu    = require("jive.ui.SimpleMenu")
local Surface       = require("jive.ui.Surface")
local Textarea      = require("jive.ui.Textarea")
local Timer         = require("jive.ui.Timer")
local Window        = require("jive.ui.Window")
local Player        = require("jive.slim.Player")

local appletManager = appletManager

module(..., Framework.constants)
oo.class(_M, Applet)

-- sted og hentetid velges i Lyrion (pluginen Yr-vær)
local FRISK      = 3600     -- sekunder mellom hver henting
local PROV_IGJEN = 20      -- ved feil
local BYTT       = 15      -- sekunder per sted når flere er valgt
local DIR = "applets/YrWeather/icons/"

local UKE  = { "YRWEATHER_WDAY_SHORT_1", "YRWEATHER_WDAY_SHORT_2", "YRWEATHER_WDAY_SHORT_3",
	"YRWEATHER_WDAY_SHORT_4", "YRWEATHER_WDAY_SHORT_5", "YRWEATHER_WDAY_SHORT_6", "YRWEATHER_WDAY_SHORT_7" }
local UKEL = { "YRWEATHER_WDAY_1", "YRWEATHER_WDAY_2", "YRWEATHER_WDAY_3",
	"YRWEATHER_WDAY_4", "YRWEATHER_WDAY_5", "YRWEATHER_WDAY_6", "YRWEATHER_WDAY_7" }
local MND  = { "YRWEATHER_MONTH_1", "YRWEATHER_MONTH_2", "YRWEATHER_MONTH_3", "YRWEATHER_MONTH_4",
	"YRWEATHER_MONTH_5", "YRWEATHER_MONTH_6", "YRWEATHER_MONTH_7", "YRWEATHER_MONTH_8",
	"YRWEATHER_MONTH_9", "YRWEATHER_MONTH_10", "YRWEATHER_MONTH_11", "YRWEATHER_MONTH_12" }
local BG, RAMME = 0x0B1118FF, 0x1C2530FF
local HVIT, GRAA, BLAA = 0xFFFFFFFF, 0xAAB2BDFF, 0x6CB8FFFF

local TEKST = {
	clearsky = "YRWEATHER_COND_CLEARSKY", fair = "YRWEATHER_COND_FAIR",
	partlycloudy = "YRWEATHER_COND_PARTLYCLOUDY", cloudy = "YRWEATHER_COND_CLOUDY",
	fog = "YRWEATHER_COND_FOG", lightrain = "YRWEATHER_COND_LIGHTRAIN",
	rain = "YRWEATHER_COND_RAIN", heavyrain = "YRWEATHER_COND_HEAVYRAIN",
	sleet = "YRWEATHER_COND_SLEET", snow = "YRWEATHER_COND_SNOW",
	rainshowers = "YRWEATHER_COND_RAINSHOWERS", sleetshowers = "YRWEATHER_COND_SLEETSHOWERS",
	snowshowers = "YRWEATHER_COND_SNOWSHOWERS", thunder = "YRWEATHER_COND_THUNDER",
}

-- MET-symbol -> ikonnavn, tekst
local function _symbol(code)
	code = code or "cloudy"
	local natt = string.find(code, "_night") and "_n" or "_d"
	local n = string.gsub(code, "_.*$", "")
	if string.find(n, "thunder") then
		return "thunder", TEKST.thunder
	elseif n == "clearsky" or n == "fair" or n == "partlycloudy" then
		return n .. natt, TEKST[n]
	elseif string.find(n, "showers") then
		local b = "rainshowers"
		if string.find(n, "snow") then b = "snowshowers"
		elseif string.find(n, "sleet") then b = "sleetshowers" end
		return b .. natt, TEKST[b]
	elseif string.find(n, "snow") then
		return "snow", TEKST.snow
	elseif string.find(n, "sleet") then
		return "sleet", TEKST.sleet
	elseif TEKST[n] then
		return n, TEKST[n]
	end
	return "cloudy", TEKST.cloudy
end

local function _grad(t)  return string.format("%d°", math.floor(t + 0.5)) end
local function _key(t)   return t.year * 10000 + t.month * 100 + t.day end
local function _komma(x) return (string.gsub(string.format("%.1f", x), "%.", ",")) end

local function _parse(list)
	if type(list) ~= "table" or #list == 0 then return nil end
	local rows, days = {}, {}
	for i, e in ipairs(list) do
		local sek, temp = tonumber(e.t), tonumber(e.temp)
		local neste = list[i + 1] and tonumber(list[i + 1].t)
		local lok = os.date("*t", sek)
		rows[#rows + 1] = { sek = sek, temp = temp, vind = tonumber(e.wind) or 0, sym = e.s1 }
		local k = _key(lok)
		local dag = days[k]
		if not dag then
			dag = { min = temp, max = temp, mm = 0 }
			days[k] = dag
		end
		dag.min = math.min(dag.min, temp)
		dag.max = math.max(dag.max, temp)
		-- nedbør: timeverdier der de finnes, ellers seks timer om gangen
		if e.m1 and neste and neste - sek <= 3600 then
			dag.mm = dag.mm + (tonumber(e.m1) or 0)
		elseif e.m6 then
			dag.mm = dag.mm + (tonumber(e.m6) or 0)
		end
		-- dagens symbol: perioden som starter nærmest kl. 12
		local avstand = math.abs(lok.hour - 12)
		if e.s6 and e.s6 ~= "" and (not dag.avstand or avstand < dag.avstand) then
			dag.avstand, dag.sym = avstand, e.s6
		end
	end
	return { rows = rows, days = days }
end


function init(self)
	self.data, self.steder, self.vis = {}, {}, 1
	self.fonter, self.ikoner, self.tekster, self.antTekst = {}, {}, {}, 0
end

function _font(self, size, fet)
	local k = size .. (fet and "b" or "r")
	if not self.fonter[k] then
		self.fonter[k] = Font:load(fet and "fonts/FreeSansBold.ttf" or "fonts/FreeSans.ttf", size)
	end
	return self.fonter[k]
end

function _ikon(self, navn, px)
	local k = navn .. "_" .. px
	if self.ikoner[k] == nil then
		local ok, img = pcall(Surface.loadImage, Surface, DIR .. k .. ".png")
		self.ikoner[k] = (ok and img) or false
	end
	return self.ikoner[k] or nil
end

-- just: "m" = midtstilt, "r" = slutter i x, ellers starter i x
function _tekst(self, screen, x, y, txt, size, farge, fet, just)
	local k = size .. (fet and "b" or "r") .. farge .. "|" .. txt
	local s = self.tekster[k]
	if not s then
		if self.antTekst > 80 then
			for _, gammel in pairs(self.tekster) do
				pcall(function() gammel:release() end)
			end
			self.tekster, self.antTekst = {}, 0
		end
		s = Surface:drawText(self:_font(size, fet), farge, txt)
		self.tekster[k] = s
		self.antTekst = self.antTekst + 1
	end
	local w = s:getSize()
	if just == "m" then x = x - math.floor(w / 2)
	elseif just == "r" then x = x - w end
	s:blit(screen, x, y)
end


function _server(self)
	local player = Player:getLocalPlayer() or Player:getCurrentPlayer()
	local server = player and player:getSlimServer()
	if server and server:isConnected() then return server end
end

-- sted 1 er valgt til noen velger noe annet
function _valgt(self, n)
	local v = tonumber(self:getSettings()["sted" .. n])
	if v == nil then return n == 1 end
	return v == 1
end

-- stedene som er fylt ut i Lyrion og valgt på denne Touch-en
function _visning(self)
	local ut = {}
	for _, n in ipairs({ 1, 2, 3 }) do
		if self:_valgt(n) and (n == 1 or self.steder[n]) then ut[#ut + 1] = n end
	end
	if #ut == 0 then ut[1] = 1 end
	return ut
end

function _hentSteder(self, ferdig)
	local server = self:_server()
	if not server then return end
	server:userRequest(function(chunk, err)
		local loop = not err and chunk and chunk.data and chunk.data.places_loop
		if type(loop) == "table" then
			self.steder = {}
			for _, p in ipairs(loop) do
				local n = tonumber(p.sted)
				if n then self.steder[n] = p.name end
			end
			if ferdig then pcall(ferdig) end
		end
	end, nil, { 'yrvaer', 'places' })
end

function _hent(self)
	local now = os.time()
	if self.nesteHenting and now < self.nesteHenting then return end
	self.nesteHenting = now + PROV_IGJEN
	local server = self:_server()
	if not server then return end
	self:_hentSteder()
	self.henter = true
	for _, n in ipairs(self:_visning()) do
		server:userRequest(function(chunk, err)
			self.henter = false
			local ok, v = pcall(_parse, not err and chunk and chunk.data and chunk.data.rows_loop or nil)
			if ok and v then
				self.data[n] = { vaer = v, hentet = tonumber(chunk.data.fetched) or os.time(), sted = chunk.data.place }
				self.nesteHenting = os.time() + (tonumber(chunk.data.refresh) or FRISK)
			else
				log:warn("YrWeather: ", tostring(v or err))
			end
			if self.window then self.window:reDraw() end
		end, nil, n == 1 and { 'yrvaer', 'weather' } or { 'yrvaer', 'weather', 'sted:' .. n })
	end
end


-- Innstillinger > Skjerm > Skjermsparere > Yr-vær: steder
function openSettings(self)
	local window = Window("text_list", self:string("YRWEATHER_STEDER"), 'settingstitle')
	local menu = SimpleMenu("menu", {})
	local function fyll()
		local valg = {}
		for _, n in ipairs({ 1, 2, 3 }) do
			if self.steder[n] then
				valg[#valg + 1] = { text = self.steder[n], style = 'item_choice',
					check = Checkbox("checkbox", function(_, paa)
						self:getSettings()["sted" .. n] = paa and 1 or 0
						self:storeSettings()
						self.nesteHenting = nil
						self:_hent()
					end, self:_valgt(n)) }
			end
		end
		menu:setItems(valg)
	end
	menu:setHeaderWidget(Textarea("help_text", self:string("YRWEATHER_STEDER_HJELP")))
	window:addWidget(menu)
	fyll()
	self:_hentSteder(fyll)
	self:tieAndShowWindow(window)
	return window
end

-- startes når Touch-en starter, så været er klart før skjermspareren kommer
function startHenting(self)
	if self.hentTimer then return end
	self.hentTimer = Timer(20000, function() self:_hent() end)
	self.hentTimer:start()
	self:_hent()
end


function openScreensaver(self)
	self:startHenting()
	local sw, sh = Framework:getScreenSize()
	local window = Window("yrweather")
	window:setShowFrameworkWidgets(false)
	self.window, self.vis, self.sistBytte = window, 1, os.time()
	window:addWidget(Canvas("debug_canvas", function(screen)
		local ok, err = pcall(self._render, self, screen, sw, sh)
		if not ok then log:error("YrWeather: ", err) end
	end))
	window:addTimer(1000, function()
		local m = os.date("%H:%M")
		if m ~= self.sistMin then
			self.sistMin = m
			window:reDraw()
		end
		local antall = #self:_visning()
		if antall > 1 and os.time() - self.sistBytte >= BYTT then
			self.sistBytte, self.vis = os.time(), self.vis % antall + 1
			window:reDraw()
		end
	end)
	local manager = appletManager:getAppletInstance("ScreenSavers")
	manager:screensaverWindow(window, nil, nil, nil, "YrWeather")
	window:show(Window.transitionFadeIn)
	return true
end


function _render(self, screen, sw, sh)
	screen:filledRectangle(0, 0, sw, sh, BG)
	local t = os.date("*t")
	self:_tekst(screen, 16, 6, os.date("%H:%M"), 82, HVIT, true)
	self:_tekst(screen, 18, 100, string.format(tostring(self:string("YRWEATHER_DATE_FMT")),
		tostring(self:string(UKEL[t.wday])), t.day, tostring(self:string(MND[t.month]))), 19, GRAA)

	local visning = self:_visning()
	if self.vis > #visning then self.vis = 1 end
	local d = self.data[visning[self.vis]]
	local v = d and d.vaer
	if v and os.time() - d.hentet > 12 * 3600 then v = nil end   -- for gammelt
	if not v then
		self:_tekst(screen, sw - 16, 60, tostring(self:string(self.henter and "YRWEATHER_LOADING" or "YRWEATHER_FETCH_ERROR")), 18, GRAA, false, "r")
	else
		local now, naa = os.time(), v.rows[1]
		for _, r in ipairs(v.rows) do
			if r.sek <= now then naa = r end
		end
		local ikon, txt = _symbol(naa.sym)
		local img = self:_ikon(ikon, 88)
		if img then img:blit(screen, 258, 4) end
		self:_tekst(screen, 356, 8, _grad(naa.temp), 54, naa.temp < 0 and BLAA or HVIT, true)
		self:_tekst(screen, 360, 72, tostring(self:string(txt)), 16, HVIT)
		local idag = v.days[_key(t)]
		if idag then
			self:_tekst(screen, sw - 12, 102, tostring(self:string("YRWEATHER_TODAY")) .. " " .. _grad(idag.max) .. " / " .. _grad(idag.min) .. "   "
				.. _komma(idag.mm) .. " mm   " .. string.format("%d m/s", math.floor(naa.vind + 0.5)), 15, GRAA, false, "r")
		end
		-- de seks neste dagene
		local b = math.floor(sw / 6)
		for i = 1, 6 do
			local dt = os.date("*t", os.time({ year = t.year, month = t.month, day = t.day + i, hour = 12 }))
			local dag = v.days[_key(dt)]
			local x = (i - 1) * b
			local mx = x + math.floor(b / 2)
			screen:filledRectangle(x + 3, 130, x + b - 4, 250, RAMME)
			self:_tekst(screen, mx, 133, tostring(self:string(UKE[dt.wday])), 16, HVIT, true, "m")
			if dag then
				local di = self:_ikon((_symbol(dag.sym)), 46)
				if di then di:blit(screen, mx - 23, 153) end
				self:_tekst(screen, mx, 201, _grad(dag.max) .. " / " .. _grad(dag.min), 15, HVIT, true, "m")
				self:_tekst(screen, mx, 224, dag.mm >= 0.1 and (_komma(dag.mm) .. " mm") or "–", 14, BLAA, false, "m")
			end
		end
	end
	self:_tekst(screen, math.floor(sw / 2), 254, (d and d.sted and (d.sted .. " · ") or "") .. tostring(self:string("YRWEATHER_ATTRIBUTION")), 12, GRAA, false, "m")
end


-- henting i bakgrunnen skal fortsette når innstillingene lukkes
function free(self)
	return false
end
