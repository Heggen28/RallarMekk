--[[ English overview: Full-Screen Bedside Alarm (VekkerskjermApplet)
     Replaces the small stock alarm popup with giant 228x180 Snooze/Off touch pads while
     preserving SqueezePlay's native AlarmSnooze fallback audio and local RTC sync. --]]

--[[
Vekkerskjerm - når vekkerklokka ringer: hele skjermen, to store knapper.
Touch-ens egen vekkerklokke (AlarmSnooze) gjør alt arbeidet: lyd, reservealarm,
slumring og tidsgrense. Vi bytter bare ut det lille vinduet. Går noe galt her,
blir Touch-ens eget vindu stående.
--]]
local ipairs, pcall, tonumber, tostring, type = ipairs, pcall, tonumber, tostring, type

local math          = require("math")
local oo            = require("loop.simple")
local os            = require("os")
local string        = require("string")
local table         = require("table")

local Applet        = require("jive.Applet")
local Canvas        = require("jive.ui.Canvas")
local Font          = require("jive.ui.Font")
local Framework     = require("jive.ui.Framework")
local Surface       = require("jive.ui.Surface")
local Timer         = require("jive.ui.Timer")
local Window        = require("jive.ui.Window")
local Player        = require("jive.slim.Player")

local appletManager = appletManager
local jnt           = jnt

module(..., Framework.constants)
oo.class(_M, Applet)

local BILDER = "applets/Vekkerskjerm/bilder/"
local SLUMRE = 420          -- 7 minutter
local TIDLIG = 700          -- ms uten trykk rett etter at skjermen kommer
local BAKGRUNN, HVIT = 0x101418FF, 0xF5F5F5FF
local KORT, TRYKT   = 0x2A2A2AFF, 0x505050FF    -- bare hvis bildene mangler

local KNAPPER = {
	{ navn = "slumre", x = 8,   y = 84, w = 228, h = 180 },
	{ navn = "av",     x = 244, y = 84, w = 228, h = 180 },
}

function vekkerRinger(self)
	return self.vindu ~= nil
end

function start(self)
	if self.startet then return end
	local a = appletManager:loadApplet("AlarmSnooze")
	if not a or type(a.openAlarmWindow) ~= "function" or type(a._alarmSnooze) ~= "function"
		or type(a._alarmOff) ~= "function" or type(a._hideAlarmWindow) ~= "function" then return end
	self.startet = true
	local vanlig = a.openAlarmWindow
	a.openAlarmWindow = function(al, ...)
		-- Touch-ens egen vekker går foran, og bytter til Touch-ens egen spiller.
		-- Husk hvilken spiller den styrte, så den kan velges igjen etterpå.
		local okF, naa = pcall(function() return Player:getCurrentPlayer() end)
		pcall(self._huskSkjerm, self)
		self:_lukkFjern(true)
		vanlig(al, ...)
		if okF and naa and al.localPlayer and naa ~= al.localPlayer then self.forrige = naa end
		local ok, err = pcall(self._overta, self, al)
		if not ok then log:error("Vekkerskjerm: ", tostring(err)) end
	end
	-- rett før vekkerskjermen lukkes: legg riktig skjerm under
	local lukk = a._hideAlarmWindow
	a._hideAlarmWindow = function(al, ...)
		if self.vindu and al.alarmWindow == self.vindu then
			local okL, errL = pcall(self._ryddUnder, self)
			if not okL then log:error("Vekkerskjerm: ", tostring(errL)) end
		end
		return lukk(al, ...)
	end
	local okS, errS = pcall(self._sperrSparere, self)
	if not okS then log:error("Vekkerskjerm: ", tostring(errS)) end
	jnt:subscribe(self)
	Framework:addListener(EVENT_MOUSE_DOWN | EVENT_IR_DOWN, function()
		self.sistTrykk = Framework:getTicks()
		return EVENT_UNUSED
	end, true)
	self.folgTimer = Timer(2000, function() pcall(self._folgSparer, self) end)
	self.folgTimer:start()
	self.forsok = 0
	self.slumreTimer = Timer(20000, function() pcall(self._settSlumre, self) end)
	self.slumreTimer:start()
end

-- sju minutter settes én gang for denne Touch-en; senere valg i Lyrion beholdes
function _settSlumre(self)
	if tonumber(self:getSettings()["slumreSatt"]) == 1 then self.slumreTimer:stop(); return end
	local p = Player:getLocalPlayer()
	local server = p and p:getSlimServer()
	if not server or not server:isConnected() then return end
	self.forsok = self.forsok + 1
	if self.forsok > 10 then self.slumreTimer:stop(); return end
	server:userRequest(function(chunk, err)
		if err then return end
		self:getSettings()["slumreSatt"] = 1
		self:storeSettings()
	end, p:getId(), { 'playerpref', 'alarmSnoozeSeconds', SLUMRE })
end

-- mens vekkerklokka ringer, får ingen skjermsparer starte (heller ikke når Touch-en er av)
function _sperrSparere(self)
	local ss = appletManager:loadApplet("ScreenSavers")
	if not ss or type(ss._activate) ~= "function" then return end
	self.sparere = ss
	local vanlig = ss._activate
	ss._activate = function(a, ...)
		if self.vindu then
			a.timer:restart(30000)
			return
		end
		return vanlig(a, ...)
	end
end

-- Hvor skjermen skal tilbake etter vekkerklokka ---------------------------
-- Skjermspareren som sto på, ellers flisene. «Spilles nå», som Touch-en åpner
-- selv når vekkerlyden starter, og menyene skal ikke komme fram.

local function _ekteSparer(k)
	return k and not string.find(k, "^NowPlaying:") and not string.find(k, "^TileFavorites:")
end

-- Når vekkerlyden starter, kan Touch-en lukke skjermspareren og åpne «Spilles nå»
-- før alarmen når hit. Derfor følger vi med på hvilken som sist sto på.
function _folgSparer(self)
	local ss = self.sparere
	if ss and not self.vindu and ss.active and #ss.active > 0 and _ekteSparer(ss.currentSS) then
		self.sisteSparer, self.sistAktiv = ss.currentSS, Framework:getTicks()
	end
end

function _huskSkjerm(self)
	if self.vindu then return end
	self:_folgSparer()
	self.sparer = nil
	if not self.sistAktiv or Framework:getTicks() - self.sistAktiv > 15000 then return end
	-- har noen trykket den bort, skal den ikke tilbake
	if self.sistTrykk and self.sistTrykk > self.sistAktiv then return end
	self.sparer = self.sisteSparer
end

function _fliser(self)
	local ok, f = pcall(function() return appletManager:getAppletInstance("TileFavorites") end)
	return ok and f and f.window or nil
end

function _spillesNaa(self)
	local ok, n = pcall(function() return appletManager:getAppletInstance("NowPlaying") end)
	return ok and n and n.window or nil
end

-- øverste vanlige vindu, ikke vekkerskjermen og ikke små varsler
function _oeverst(self)
	for _, w in ipairs(Framework.windowStack) do
		if not w.alwaysOnTop and not w.transient then return w end
	end
end

function _ryddUnder(self)
	local np = self:_spillesNaa()
	if np and Framework:isWindowInStack(np) then np:hide(Window.transitionNone) end
	local f = self:_fliser()
	if not f or self:_oeverst() ~= f then
		appletManager:loadApplet("TileFavorites"):openScreensaver()
	end
	local sparer = self.sparer
	self.sparer = nil
	self.lukket = Framework:getTicks()
	-- skjermspareren som sto på, så snart flisene slipper den til (lyden kan bruke
	-- litt tid på å stoppe)
	if self.sparerTimer then self.sparerTimer:stop() end
	if sparer then
		local forsok = 0
		self.sparerTimer = Timer(500, function()
			forsok = forsok + 1
			local ok, ferdig = pcall(function()
				local ss = self.sparere
				if self.vindu or forsok > 50 or self:_trykketEtter() or not ss:isSoftPowerOn() then return true end
				if #(ss.active or {}) > 0 then return true end
				local topp = Framework.windowStack[1]
				if not topp or not topp:canActivateScreensaver() then return false end
				ss:_activate(sparer, true)
				return true
			end)
			if not ok or ferdig then self.sparerTimer:stop() end
		end)
		self.sparerTimer:start()
	end
	-- kommer «Spilles nå» fram igjen når musikken settes tilbake, lukkes den
	local ganger = 0
	if self.npTimer then self.npTimer:stop() end
	self.npTimer = Timer(500, function()
		ganger = ganger + 1
		local ok = pcall(function()
			if self.vindu or ganger > 40 or self:_trykketEtter() then
				self.npTimer:stop()
				return
			end
			local n = self:_spillesNaa()
			if n and self:_oeverst() == n then
				n:hide(Window.transitionNone)
				local fl = self:_fliser()
				if (not fl or self:_oeverst() ~= fl) and #(self.sparere.active or {}) == 0 then
					appletManager:loadApplet("TileFavorites"):openScreensaver()
				end
			end
		end)
		if not ok then self.npTimer:stop() end
	end)
	self.npTimer:start()
end

-- har noen trykket etter at vekkerskjermen ble lukket, bestemmer de selv
function _trykketEtter(self)
	return self.sistTrykk and self.lukket and self.sistTrykk > self.lukket + 1200
end

-- hvert sekund: er vekkerskjermen øverst? Ellers flyttes den dit.
function _vakt(self, window)
	if self.vindu ~= window then return false end
	if self.fjern and (not self.fjern:isConnected() or self.fjern:getAlarmState() ~= 'active') then
		self:_lukkFjern()
		return false
	end
	local stack = Framework.windowStack
	if stack[1] ~= window then
		log:warn("Vekkerskjerm: et annet vindu lå øverst, flytter vekkerskjermen opp")
		for i, w in ipairs(stack) do
			if w == window then table.remove(stack, i) break end
		end
		table.insert(stack, 1, window)
	end
	-- en skjermsparer som alt var åpen, skal ikke ta trykkene
	local ss = self.sparere
	if ss and ss.active and #ss.active > 0 then
		local gamle = ss.active
		ss.active = {}
		ss.isScreenSaverActive = false
		for _, w in ipairs(gamle) do w:hide(Window.transitionNone) end
	end
	window:reDraw()      -- også etter en overgang som har tegnet over
	return true
end

function _minutter(al)
	local s = tonumber(al.localPlayer and al.localPlayer:getAlarmSnoozeSeconds()) or SLUMRE
	return math.max(1, math.floor(s / 60 + 0.5))
end

-- Touch-ens egen vekkerklokke: bytt ut det lille vinduet
function _overta(self, al)
	local gammelt = al.alarmWindow
	if not gammelt or gammelt == self.vindu then return end
	local window = self:_apne(_minutter(al),
		function() al:_alarmSnooze() end,
		function() al:_alarmOff(true) end,
		function() self:_tilForrige(al) end)
	-- fra nå av er dette alarmvinduet for Touch-ens egen kode
	al.alarmWindow = window
	al.timeWidget  = { setValue = function() end }
	gammelt:hide(Window.transitionNone)
end

-- etter AV: velg igjen spilleren Touch-en styrte før (ikke ved slumring)
function _tilForrige(self, al)
	local f = self.forrige
	if not f then return end
	Timer(4000, function()
		pcall(function()
			if self.vindu or al.alarmInProgress or self.forrige ~= f then return end
			self.forrige = nil
			if f:isConnected() then appletManager:callService("setCurrentPlayer", f) end
		end)
	end, true):start()
end


-- en annen spiller, som Touch-en styrer akkurat nå -----------------------

function notify_playerAlarmState(self, player, alarmState)
	local ok, err = pcall(self._fjernSjekk, self, player)
	if not ok then log:error("Vekkerskjerm: ", tostring(err)) end
	local okL, errL = pcall(self._lokalSynk, self, player, alarmState)
	if not okL then log:error("Vekkerskjerm: ", tostring(errL)) end
end

-- TRM: slumring og AV som kommer fra serveren (Orange Squeeze, Lyrion i nettleser,
-- kommando) når ikke Touch-ens egen vekker (AlarmSnooze). Den teller da «lyden mangler» hvert
-- 5. sekund under slumringen og spiller sin egen reservealarm etter ca. 65 s, og vekkerskjermen
-- blir stående etter AV. Bare overganger fra active/snooze teller, så et gammelt «set» rett etter
-- at Touch-ens egen tidtaker har gått, ikke slår av alarmen. Vi bruker ikke AlarmSnooze sin
-- slumretidtaker, for den sender «play» til serveren når slumringen er over.
function _lokalSynk(self, player, state)
	if not player or not player:isLocal() then return end
	local forrige = self.lokalTilstand
	self.lokalTilstand = state
	if state == forrige then return end
	local al = appletManager:loadApplet("AlarmSnooze")
	if not al or not al.alarmInProgress then return end
	if state == 'snooze' and forrige == 'active' then
		log:warn("Vekkerskjerm: serveren slumrer, Touch-ens vekker venter også")
		al:_stopDecodeStatePoller()
		al:_silenceFallbackAlarm()
		al.failedAudioTicker = 0
		if al.alarmWindow then al:_hideAlarmWindow() end
		-- svarer ikke serveren når slumringen skal være over, ringer Touch-en selv
		local sek = tonumber(player:getAlarmSnoozeSeconds()) or SLUMRE
		if self.slumreVakt then self.slumreVakt:stop() end
		self.slumreVakt = Timer(sek * 1000 + 20000, function()
			if al.alarmInProgress and self.lokalTilstand ~= 'active' then
				log:warn("Vekkerskjerm: slumringen er over uten svar fra serveren, Touch-ens vekker tar over")
				al:openAlarmWindow()
			end
		end, true)
		self.slumreVakt:start()
	elseif state == 'active' and forrige == 'snooze' then
		if self.slumreVakt then self.slumreVakt:stop() end
		al.failedAudioTicker = 0
		al:openAlarmWindow()
	elseif (state == 'none' or state == 'set') and (forrige == 'active' or forrige == 'snooze') then
		log:warn("Vekkerskjerm: serveren har slått av alarmen, Touch-ens vekker slås av lokalt")
		if self.slumreVakt then self.slumreVakt:stop() end
		al:_silenceFallbackAlarm()
		al.alarmInProgress = nil
		al:_stopSnoozeTimer()
		al:_stopDecodeStatePoller()
		if al.alarmWindow then al:_hideAlarmWindow() end
	end
end

function notify_playerCurrent(self, player)
	local ok, err = pcall(function()
		if self.fjern and self.fjern ~= player then self:_lukkFjern() end
		self:_fjernSjekk(player)
	end)
	if not ok then log:error("Vekkerskjerm: ", tostring(err)) end
end

-- utenRydding: Touch-ens egen vekker overtar med en gang
function _lukkFjern(self, utenRydding)
	if not self.fjern then return end
	self.fjern = nil
	local w = self.vindu
	if not w then return end
	if not utenRydding then
		local ok, err = pcall(self._ryddUnder, self)
		if not ok then log:error("Vekkerskjerm: ", tostring(err)) end
	end
	w:hide(Window.transitionNone)
end

function _fjernSjekk(self, player)
	if not player or player:isLocal() or player ~= Player:getCurrentPlayer() then return end
	if player:getAlarmState() ~= 'active' then
		if self.fjern == player then self:_lukkFjern() end
		return
	end
	if self.vindu then return end
	-- rett etter et trykk kan et gammelt svar fra serveren komme
	if self.fjernTrykk and self.fjernTrykt == player and Framework:getTicks() - self.fjernTrykk < 5000 then return end

	local sek = tonumber(player:getAlarmSnoozeSeconds()) or 540
	if sek == 540 then      -- Lyrions standard; hos oss er slumring sju minutter
		sek = SLUMRE
		local server = player:getSlimServer()
		if server then
			server:userRequest(function() end, player:getId(), { 'playerpref', 'alarmSnoozeSeconds', SLUMRE })
		end
	end
	local function gjort()
		self.fjernTrykk, self.fjernTrykt = Framework:getTicks(), player
		self:_lukkFjern()
	end
	pcall(self._huskSkjerm, self)
	appletManager:callService("deactivateScreensaver")
	self:_apne(math.max(1, math.floor(sek / 60 + 0.5)),
		function() player:snooze() gjort() end,
		function()
			-- «stop» er med en gang; «pause» toner ned lyden først
			player:call({ 'stop' })
			player:stopAlarm(true)
			gjort()
		end,
		function() self.fjern = nil end)
	self.fjern = player
end


-- selve skjermen ---------------------------------------------------------

function _apne(self, minutter, gjorSlumre, gjorAv, vedLukking)
	self:_fonter()
	local sw, sh = Framework:getScreenSize()
	local window = Window("vekkerskjerm")
	window:setShowFrameworkWidgets(false)
	window:setAllowScreensaver(false)
	self.trykt, self.apnet = nil, Framework:getTicks()
	self.min = minutter
	window:addWidget(Canvas("debug_canvas", function(screen)
		local ok, err = pcall(self._tegn, self, screen, sw, sh)
		if not ok then log:error("Vekkerskjerm: ", tostring(err)) end
	end))

	local function slumre() gjorSlumre(); return EVENT_CONSUME end
	local function av()     gjorAv(); return EVENT_CONSUME end
	local function ingen()  return EVENT_CONSUME end
	window:addActionListener("power", self, function() gjorAv(); return EVENT_UNUSED end)
	window:addActionListener("mute", self, slumre)
	window:addActionListener("pause", self, av)
	for _, n in ipairs({ "back", "go", "go_home", "go_home_or_now_playing", "go_now_playing" }) do
		pcall(function() window:addActionListener(n, self, ingen) end)
	end

	window:addListener(EVENT_MOUSE_DOWN, function(event)
		self.trykt = self:_treff(event:getMouse())
		window:reDraw()
		return EVENT_CONSUME
	end)
	window:addListener(EVENT_MOUSE_UP, function()
		self.trykt = nil
		window:reDraw()
		return EVENT_CONSUME
	end)
	window:addListener(EVENT_MOUSE_DRAG, ingen)
	window:addListener(EVENT_MOUSE_HOLD, ingen)
	window:addListener(EVENT_MOUSE_PRESS, function(event)
		local k = self:_treff(event:getMouse())
		if not k or Framework:getTicks() - self.apnet < TIDLIG then return EVENT_CONSUME end
		local ok, err = pcall(function()
			if k == "slumre" then gjorSlumre() else gjorAv() end
		end)
		if not ok then log:error("Vekkerskjerm: ", tostring(err)) end
		return EVENT_CONSUME
	end)
	window:addListener(EVENT_WINDOW_POP, function()
		if self.vindu == window then
			self.vindu = nil
			if self.vaktTimer then self.vaktTimer:stop(); self.vaktTimer = nil end
			pcall(function() appletManager:callService("restartScreenSaverTimer") end)
			pcall(vedLukking)
		end
		return EVENT_UNUSED
	end)

	window:setAlwaysOnTop(true)
	window:show(Window.transitionNone)
	self.vindu = window
	-- egen klokke: vinduets egne stopper hvis et annet vindu tror det ligger øverst
	if self.vaktTimer then self.vaktTimer:stop() end
	self.vaktTimer = Timer(1000, function()
		local ok, err = pcall(self._vakt, self, window)
		if not ok then log:error("Vekkerskjerm: ", tostring(err)) end
	end)
	self.vaktTimer:start()
	-- vekk lyset hvis skjermen er dempet
	pcall(function() appletManager:callService("setBrightness", "on") end)
	return window
end

function _treff(self, x, y)
	for _, k in ipairs(KNAPPER) do
		if x >= k.x and x < k.x + k.w and y >= k.y and y < k.y + k.h then return k.navn end
	end
end

function _fonter(self)
	if self.fontKl then return end
	self.fontKl   = Font:load("fonts/FreeSansBold.ttf", 64)
	self.fontMid  = Font:load("fonts/FreeSansBold.ttf", 30)
	self.bilder = {}
	for _, k in ipairs(KNAPPER) do
		for _, n in ipairs({ k.navn, k.navn .. "_trykt" }) do
			local ok, img = pcall(Surface.loadImage, Surface, BILDER .. n .. ".png")
			self.bilder[n] = ok and img or nil
		end
	end
end

function _midt(self, screen, font, txt, x, y)
	local s = Surface:drawText(font, HVIT, txt)
	if not s then return end
	local w = s:getSize()
	s:blit(screen, x - math.floor(w / 2), y)
	s:release()
end

function _tegn(self, screen, sw, sh)
	screen:filledRectangle(0, 0, sw, sh, BAKGRUNN)
	self:_midt(screen, self.fontKl, os.date("%H:%M"), math.floor(sw / 2), 4)
	for _, k in ipairs(KNAPPER) do
		local trykt = self.trykt == k.navn
		local img = self.bilder[trykt and (k.navn .. "_trykt") or k.navn]
		if img then
			img:blit(screen, k.x, k.y)
		else
			screen:filledRectangle(k.x, k.y, k.x + k.w - 1, k.y + k.h - 1, trykt and TRYKT or KORT)
		end
		local label = k.navn == "slumre"
			and string.format(tostring(self:string("VEKKERSKJERM_MINUTES")), self.min)
			or tostring(self:string("VEKKERSKJERM_OFF"))
		self:_midt(screen, self.fontMid, label,
			k.x + math.floor(k.w / 2), k.y + 130)
	end
end

-- må bli liggende
function free(self)
	return false
end
