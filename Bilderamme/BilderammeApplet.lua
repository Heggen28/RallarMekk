--[[ English overview: Photo Frame Screensaver (BilderammeApplet)
     Displays curated photo slideshows with a subtle corner clock on Squeezebox Touch,
     backed by the server-side Bilderamme plugin (images pre-scaled on LMS). --]]

--[[
Bilderamme med klokke - skjermsparer for Squeezebox Touch.
Bildene kommer fra Lyrion-pluginen Bilderamme (bilderamme par).
--]]
local ipairs, pcall, select, tonumber, tostring, type = ipairs, pcall, select, tonumber, tostring, type

local oo            = require("loop.simple")
local os            = require("os")
local math          = require("math")
local string        = require("string")
local table         = require("table")

local Applet        = require("jive.Applet")
local Canvas        = require("jive.ui.Canvas")
local Font          = require("jive.ui.Font")
local Framework     = require("jive.ui.Framework")
local RadioButton   = require("jive.ui.RadioButton")
local RadioGroup    = require("jive.ui.RadioGroup")
local SimpleMenu    = require("jive.ui.SimpleMenu")
local Surface       = require("jive.ui.Surface")
local Window        = require("jive.ui.Window")
local Player        = require("jive.slim.Player")
local RequestHttp   = require("jive.net.RequestHttp")
local SocketHttp    = require("jive.net.SocketHttp")

local appletManager = appletManager
local jnt           = jnt
local jiveMain      = jiveMain

module(..., Framework.constants)
oo.class(_M, Applet)

local SEKUNDER = 10      -- hvor lenge hvert bilde vises, til serveren har svart
local TRINN    = { 5, 10, 15, 20, 30, 45, 60, 120, 180, 300, 600, 900, 1800, 2700, 3600, 5400, 7200 }
local HUSK     = 50      -- så mange viste bilder kan man bla tilbake i
local VENT     = 30      -- sekunder til nytt forsøk etter feil
local HVIT, SVART, GRAA = 0xFFFFFFFF, 0x000000FF, 0xAAB2BDFF

function init(self)
	self.liste, self.nr = {}, 0
	self.vist, self.plass = {}, 0     -- viste bilder, så det går an å bla tilbake
	self.nesteBilde = 0
	self.fontStor = Font:load("fonts/FreeSansBold.ttf", 48)
	self.fontLiten = Font:load("fonts/FreeSans.ttf", 18)
end

function _server(self)
	local player = Player:getLocalPlayer() or Player:getCurrentPlayer()
	local server = player and player:getSlimServer()
	if server and server:isConnected() then return server end
end

-- tiden som er valgt på spilleren, ellers tiden fra Lyrion
function _tid(self)
	local s = tonumber(self:getSettings()["sekunder"]) or 0
	if s >= 5 then return s end
	return self.sekunder or SEKUNDER
end

function _nyTid(self)
	if self.sistByttet then self.nesteBilde = self.sistByttet + self:_tid() end
end

local function _T(self, k, ...)
	local s = tostring(self:string(k))
	if select('#', ...) > 0 then
		return string.format(s, ...)
	end
	return s
end

local function _navn(self, s)
	if s < 60 then return _T(self, "BILDERAMME_SEKUNDER", s) end
	if s == 60 then return _T(self, "BILDERAMME_MINUTT_1") end
	if s < 3600 then return _T(self, "BILDERAMME_MINUTTER", s / 60) end
	if s == 3600 then return _T(self, "BILDERAMME_TIME_1") end
	if s == 5400 then return _T(self, "BILDERAMME_TIMER_1_5") end
	return _T(self, "BILDERAMME_TIMER", s / 3600)
end

-- Innstillinger > Skjerm > Skjermsparere > Bilderamme: tid per bilde
function openSettings(self, menuItem)
	local valgt = tonumber(self:getSettings()["sekunder"]) or 0
	local group = RadioGroup()
	local function knapp(tekst, s)
		return {
			text = tekst,
			style = 'item_choice',
			check = RadioButton("radio", group, function()
				self:getSettings()["sekunder"] = s
				self:storeSettings()
				self:_nyTid()
			end, valgt == s),
		}
	end
	local valg = { knapp(_T(self, "BILDERAMME_FOLG_LYRION"), 0) }
	for _, s in ipairs(TRINN) do
		valg[#valg + 1] = knapp(_navn(self, s), s)
	end
	local window = Window("text_list", self:string("BILDERAMME_TID"), 'settingstitle')
	window:addWidget(SimpleMenu("menu", valg))
	self:tieAndShowWindow(window)
	return window
end

-- leser visningstiden fra serveren hvert minutt
function _sjekkTid(self)
	local naa = os.time()
	if self.nesteSjekk and naa < self.nesteSjekk then return end
	local server = self:_server()
	if not server then return end
	self.nesteSjekk = naa + 50
	server:userRequest(function(chunk, err)
		local s = not err and chunk and chunk.data and tonumber(chunk.data.seconds)
		if s and s >= 5 and s ~= self.sekunder then
			self.sekunder = s
			self:_nyTid()
		end
	end, nil, { 'bilderamme', 'status' })
end

-- ny liste hentes når den forrige er brukt opp
function _hentListe(self, server)
	self.venterListe = os.time()
	server:userRequest(function(chunk, err)
		self.venterListe = nil
		local d = not err and chunk and chunk.data and chunk.data.data
		if type(d) == "table" and #d > 0 then
			self.liste, self.nr, self.nesteBilde = d, 0, 0
		else
			self.nesteBilde = os.time() + VENT
		end
	end, nil, { 'bilderamme', 'par' })
end

function _hentBilde(self, server, sti, ferdig)
	local ip, port = server:getIpPort()
	if not ip then return ferdig(nil) end
	local http = SocketHttp(jnt, ip, port, "Bilderamme")
	http:fetch(RequestHttp(function(chunk, err)
		if chunk then
			local ok, img = pcall(Surface.loadImageData, Surface, chunk, #chunk)
			ferdig(ok and img or nil)
		elseif err then
			log:warn("Bilderamme: ", tostring(err))
			ferdig(nil)
		end
	end, 'GET', "http://" .. ip .. ":" .. port .. "/" .. sti,
		{ headers = { ["Connection"] = "close" } }))   -- serveren lukker, så ingen ledig forbindelse blir liggende
end

-- ett liggende bilde, eller to stående som deler skjermen
function _hentVisning(self, server, e)
	self.runde = (self.runde or 0) + 1
	local runde = self.runde
	self.venterBilde = os.time()
	local function vis(a, b)
		if runde ~= self.runde then
			if a and a ~= self.bilde and a ~= self.bilde2 then pcall(function() a:release() end) end
			if b and b ~= a and b ~= self.bilde and b ~= self.bilde2 then pcall(function() b:release() end) end
			return
		end   -- svaret kom for sent
		self.venterBilde = nil
		if not a then a, b = b, nil end
		if not a then
			-- bildet finnes ikke lenger på serveren: hent ny liste i stedet for å bli stående
			self.liste, self.nr = {}, 0
			self.nesteBilde = os.time() + 5
			if self.vist[self.plass] == e then
				table.remove(self.vist, self.plass)
				self.plass = self.plass - 1
			end
		else
			local g1, g2 = self.bilde, self.bilde2
			self.bilde, self.bilde2 = a, b
			if g1 and g1 ~= a and g1 ~= b then pcall(function() g1:release() end) end
			if g2 and g2 ~= a and g2 ~= b and g2 ~= g1 then pcall(function() g2:release() end) end
			if self.window then self.window:reDraw() end
		end
	end
	self:_hentBilde(server, e.image, function(a)
		if type(e.image2) == "string" and runde == self.runde then
			self:_hentBilde(server, e.image2, function(b) vis(a, b) end)
		else
			vis(a)
		end
	end)
end

function _neste(self)
	local naa = os.time()
	-- et svar som aldri kommer, skal ikke stoppe visningen
	if self.venterListe and naa - self.venterListe > 60 then self.venterListe = nil end
	if self.venterBilde and naa - self.venterBilde > 60 then self.venterBilde = nil end
	if self.venterListe or self.venterBilde or naa < self.nesteBilde then return end
	local server = self:_server()
	if not server then return end
	local e
	if self.plass < #self.vist then
		-- har bladd tilbake: gå fram igjen gjennom de samme bildene
		self.plass = self.plass + 1
		e = self.vist[self.plass]
	else
		self.nr = self.nr + 1
		e = self.liste[self.nr]
		if not e then
			self:_hentListe(server)
			return
		end
		if type(e.image) ~= "string" then return end
		self.vist[#self.vist + 1] = e
		if #self.vist > HUSK then table.remove(self.vist, 1) end
		self.plass = #self.vist
	end
	self:_vis(server, e)
end

function _vis(self, server, e)
	self.sistByttet = os.time()
	self.nesteBilde = self.sistByttet + self:_tid()
	self:_hentVisning(server, e)
end

-- Trykk når spilleren er av:
--   oppe til venstre = av/på-knappen (der den vises), nede til venstre = forrige, nede til høyre = neste.
-- Reagerer når fingeren treffer skjermen, så et lite drag eller et langt trykk også teller.
function _trykk(self, event, sw, sh)
	if jiveMain:getSoftPowerState() ~= "off" then return EVENT_UNUSED end
	local x, y = event:getMouse()
	if event:getType() == EVENT_MOUSE_DOWN then
		self.hjorne = x < sw / 3 and y < sh * 0.35
	end
	-- i hjørnet gjelder det vanlige: av/på-knappen kommer fram
	if self.hjorne then return EVENT_UNUSED end
	if event:getType() ~= EVENT_MOUSE_DOWN or y < sh * 0.35 then return EVENT_CONSUME end

	local naa = Framework:getTicks()
	if self.sistTrykk and naa - self.sistTrykk < 250 then return EVENT_CONSUME end
	self.sistTrykk = naa
	if x >= sw / 2 then
		self.venterBilde, self.nesteBilde = nil, 0
		self:_neste()
	else
		local server = self:_server()
		if server and self.plass > 1 then
			self.plass = self.plass - 1
			self:_vis(server, self.vist[self.plass])
		end
	end
	return EVENT_CONSUME
end

function openScreensaver(self)
	local sw, sh = Framework:getScreenSize()
	local window = Window("bilderamme")
	window:setShowFrameworkWidgets(false)
	self.window = window
	self.nesteBilde = 0
	window:addWidget(Canvas("debug_canvas", function(screen)
		local ok, err = pcall(self._tegn, self, screen, sw, sh)
		if not ok then log:error("Bilderamme: ", err) end
	end))
	window:addTimer(1000, function()
		local ok, err = pcall(self._neste, self)
		pcall(self._sjekkTid, self)
		if not ok then log:error("Bilderamme: ", err) end
		local m = os.date("%H:%M")
		if m ~= self.sistMin then
			self.sistMin = m
			window:reDraw()
		end
	end)
	local manager = appletManager:getAppletInstance("ScreenSavers")
	manager:screensaverWindow(window, nil, nil, nil, "Bilderamme")
	-- må komme etter screensaverWindow: den nyeste lytteren spørres først
	window:addListener(EVENT_MOUSE_DOWN | EVENT_MOUSE_UP | EVENT_MOUSE_PRESS | EVENT_MOUSE_HOLD | EVENT_MOUSE_DRAG, function(event)
		local ok, svar = pcall(self._trykk, self, event, sw, sh)
		if not ok then
			log:error("Bilderamme: ", svar)
			return EVENT_UNUSED
		end
		return svar
	end)
	window:show(Window.transitionFadeIn)
	self:_neste()
	return true
end

-- hvit tekst med svart skygge, så den synes på alle bilder
function _skygge(self, screen, font, txt, x, y)
	local s = Surface:drawText(font, SVART, txt)
	if s then
		s:blit(screen, x + 2, y + 2)
		s:blit(screen, x - 1, y - 1)
		s:release()
	end
	local h = Surface:drawText(font, HVIT, txt)
	if h then
		h:blit(screen, x, y)
		h:release()
	end
end

function _tegn(self, screen, sw, sh)
	screen:filledRectangle(0, 0, sw, sh, SVART)
	if self.bilde then
		local w, h = self.bilde:getSize()
		if self.bilde2 then
			local w2, h2 = self.bilde2:getSize()
			self.bilde:blit(screen, math.floor((sw / 2 - w) / 2), math.floor((sh - h) / 2))
			self.bilde2:blit(screen, math.floor(sw / 2 + (sw / 2 - w2) / 2), math.floor((sh - h2) / 2))
		else
			self.bilde:blit(screen, math.floor((sw - w) / 2), math.floor((sh - h) / 2))
		end
	else
		local vent = Surface:drawText(self.fontLiten, GRAA, _T(self, "BILDERAMME_HENTER"))
		if vent then
			vent:blit(screen, 16, 16)
			vent:release()
		end
	end
	local kl = os.date("%H:%M")
	local w = self.fontStor:width(kl)
	self:_skygge(screen, self.fontStor, kl, sw - w - 14, sh - 60)
end

function free(self)
	self.window = nil
	local b1, b2 = self.bilde, self.bilde2
	self.bilde, self.bilde2 = nil, nil
	if b1 then pcall(function() b1:release() end) end
	if b2 and b2 ~= b1 then pcall(function() b2:release() end) end
	return false
end
