--[[ English overview: Frosted-Glass Tile Boards (TileFavoritesApplet)
     Role-based 4x2 / 3x2 / 2x2 home screen on Squeezebox Touch driven by TrmTouchBoard,
     with live Resume cover art, server-enforced kids lock, and wake touch-swallow guard. --]]

--[[
TileFavorites (TRM 2.0) - Flersidig flisbrett med brukerprofiler på Squeezebox Touch.

Støtter:
  * Brukerprofiler styrt fra TRM Kontrollpanel i Lyrion (Standard, Familie, Barn 4x2=8 fliser, Enkel XL 3x2/2x2)
  * Rutenett 4x2, 3x2 eller 2x2 og ubegrenset antall sider (bytt med 1/2-knapp eller sveip!)
  * App-fliser (NRK Radio, Storytel, Pocket Casts, Roon, Sovetimer, Vekkerklokke)
  * «Fortsett»-fliser (Storytel & Pocket Casts med direkte omslag og hopp til bokmerke)
  * Direktekanaler, podkaster, bestemte lydbøker og Lyrion/Spotify-favoritter
  * Kort trykk på statuslinja mens noe spiller = åpner TRM Spiller nå (med 2-trinns bok-spoler!)
  * Hold 1 sek på statuslinja = vanlig Hjem-meny (låst til 5 sek hold på Hjem i låst profil)
  * Automatisk tilbakefall til vanlige Lyrion-favoritter hvis TrmKomplett ikke er aktiv på serveren.
--]]

local ipairs, pairs, pcall, select, setmetatable, tostring, tonumber, type = ipairs, pairs, pcall, select, setmetatable, tostring, tonumber, type

local oo            = require("loop.simple")
local math          = require("math")
local os            = require("os")
local string        = require("string")
local table         = require("jive.utils.table")

local Applet        = require("jive.Applet")
local Canvas        = require("jive.ui.Canvas")
local Checkbox      = require("jive.ui.Checkbox")
local Font          = require("jive.ui.Font")
local Framework     = require("jive.ui.Framework")
local SimpleMenu    = require("jive.ui.SimpleMenu")
local Surface       = require("jive.ui.Surface")
local Timer         = require("jive.ui.Timer")
local Window        = require("jive.ui.Window")
local Player        = require("jive.slim.Player")

local okFixed, FASTE = pcall(require, "applets.TileFavorites.FixedTiles")
if not okFixed or type(FASTE) ~= "table" or not FASTE.tiles then FASTE = nil end
local FIXED = nil

local jnt           = jnt
local appletManager = appletManager
local jiveMain      = jiveMain

module(..., Framework.constants)
oo.class(_M, Applet)

local BAR_H   = 46
local GAP     = 6
local LABEL_H = 20

local C_BG        = 0x101418FF
local C_TILE      = 0x2A3038FF
local C_TILE_PLAY = 0x1C4F2BFF
local C_EMPTY     = 0x1A1E23FF
local C_PLAY      = 0x3CD070FF
local C_START     = 0xFFD23CFF
local C_TEXT      = 0xFFFFFFFF
local C_DIM       = 0xAAB2BDFF
local C_BAR       = 0x000000FF
local C_BTN       = 0x39414CFF
local C_NAVY      = 0x1E3A5FFF
local C_STOP      = 0xC8323CFF

local POLL_MS            = 12000
local BOARD_RELOAD_MS    = 45000
local DEBOUNCE_MS        = 650
local STATUS_COALESCE_MS = 250
local STARTING_TIMEOUT   = 12
local LOCK_HOLD_MS       = 5000

local ALARM_MENU_ID = "settingsAlarm"
local RIGHTS_MS     = 60000

-- Rettigheter per spiller fra TRM Rettigheter i Lyrion («trm rights»). Mangler noe: nøytralt.
local NOYTRAL   = { lock_menu = 0, hide_settings = 0, app_nrkradio = 1, app_storytel = 1, app_pocketcasts = 1 }
local RETT_FELT = { "lock_menu", "hide_settings", "app_nrkradio", "app_storytel", "app_pocketcasts" }
-- Innstillinger og Mine funksjoner, med noden de settes tilbake i
local SKJUL_ID  = { "settings", "mineFunksjoner" }
local SKJUL_NODE = { settings = "home", mineFunksjoner = "settings" }
local SPOTIFY_LOGO  = "/plugins/Spotty/html/images/icon.png"

local function _font(size)
	return Font:load("fonts/FreeSansBold.ttf", size)
end

local function _chop(s)
	return (string.gsub(s, "[%z\1-\127\192-\255][\128-\191]*$", ""))
end

local function _fit(font, text, maxw)
	text = tostring(text or "")
	if font:width(text) <= maxw then return text end
	while #text > 0 and font:width(text .. "...") > maxw do
		text = _chop(text)
	end
	return text .. "..."
end

-- Lange navn: ta bort undertittel («Bok: undertittel», «Program - del 3»), og bruk mindre skrift før «...»
local function _kortNavn(text)
	text = tostring(text or "")
	for _, skille in ipairs({ ": ", " - ", " \226\128\147 ", " | ", " (" }) do
		local i = string.find(text, skille, 4, true)
		if i then text = string.sub(text, 1, i - 1) end
	end
	return text
end

local function _box(screen, x, y, w, h, thick, color)
	for i = 0, thick - 1 do
		screen:rectangle(x + i, y + i, x + w - 1 - i, y + h - 1 - i, color)
	end
end

local function _inside(b, x, y)
	return b and x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h
end

local LOGO_DIR = "applets/TileFavorites/logos/"
local _logoCache = {}

local function _slug(name)
	return (string.gsub(string.gsub(string.gsub(string.lower(name or ""), "%+", "pluss"), "[^%w]+", "_"), "^_*(.-)_*$", "%1"))
end

local function _logo(name)
	if not name or name == "" then return nil end
	if _logoCache[name] == nil then
		local ok, img = pcall(Surface.loadImage, Surface, LOGO_DIR .. name .. ".png")
		_logoCache[name] = (ok and img) or false
	end
	return _logoCache[name] or nil
end

-- lite merke i hjørnet som viser hvor en favoritt kommer fra (Spotify, TIDAL, Radio Paradise)
local function _merkeFor(url, kind)
	url = tostring(url or "")
	if kind == "resume_st" or kind == "st_book" then return _logo("_merke_storytel") end
	if kind == "resume_pc" then return _logo("_merke_pocketcasts") end
	if string.find(url, "^spotify:") then return _logo("_merke_spotify") end
	if string.find(url, "^tidal:") then return _logo("_merke_tidal") end
	if string.find(url, "^radioparadise:") then return _logo("_merke_radioparadise") end
	return nil
end

-- Spotify og TIDAL har eget omslag for spillelister og album: det går foran våre kort
local function _egetOmslag(t)
	local url = tostring(t.url or "")
	return t.image and t.image ~= "" and (string.find(url, "^spotify:") or string.find(url, "^tidal:")) and true or false
end

local _fitCache = setmetatable({}, { __mode = "k" })
local function _sized(img, w, h)
	local iw, ih = img:getSize()
	if iw == w and ih == h then return img end
	local bySize = _fitCache[img]
	if not bySize then
		bySize = {}
		_fitCache[img] = bySize
	end
	local key = w .. "x" .. h
	local s = bySize[key]
	if s then return s end
	local ant = 0
	for _ in pairs(bySize) do ant = ant + 1 end
	if ant >= 4 then
		for k, oldSurf in pairs(bySize) do
			pcall(function() oldSurf:release() end)
			bySize[k] = nil
		end
	end
	s = img:zoom(w / iw, h / ih, 1)
	bySize[key] = s
	return s
end

local function _T(self, k, ...)
	local s = tostring(self:string(k))
	if select('#', ...) > 0 then return string.format(s, ...) end
	return s
end

local function _appBadgeText(self, kind, ref)
	if kind == "app" then
		if ref == "nrk" then return "NRK" end
		if ref == "storytel" then return "STORYTEL" end
		if ref == "pocket" then return _T(self, "TILEFAV_BADGE_PODCAST") end
		if ref == "roon" then return "ROON" end
		if ref == "horespill" then return _T(self, "TILEFAV_BADGE_ARCHIVE") end
		if ref == "sleep" then return _T(self, "TILEFAV_BADGE_SLEEP") end
		if ref == "alarm" then return "ALARM" end
		return "APP"
	elseif kind == "resume_st" or kind == "st_book" then
		return _T(self, "TILEFAV_BADGE_AUDIOBOOK")
	elseif kind == "resume_pc" then
		return _T(self, "TILEFAV_BADGE_PODCAST")
	elseif kind == "lms_app" then
		return "APP"
	end
	return nil
end

------------------------------------------------------------------------
-- Oppstart / Avslutning / Innstillinger
------------------------------------------------------------------------

function init(self)
	self.cols       = 4
	self.rows       = 2
	self.page       = 0
	self.totalPages = 1
	self.allTiles   = {}
	self.tiles      = {}
	self.status     = {}
	self.lastAction = 0
	self.maxVol     = 100
	self.lockMenu   = false
	self.roonIp     = ""
	self.trmActive  = false
end

local function _frigjorEgneFlisFlater(liste)
	for _, g in ipairs(liste or {}) do
		for _, felt in ipairs({ "tagSurf", "letterSurf", "subSurf", "labelSurf", "fylt" }) do
			if g[felt] then
				pcall(function() g[felt]:release() end)
				g[felt] = nil
			end
		end
	end
end

function free(self)
	jnt:unsubscribe(self)
	if self.pollTimer then self.pollTimer:stop() end
	if self.favTimer then self.favTimer:stop() end
	if self.barnTimer then self.barnTimer:stop() end
	if self.npOpenTimer then self.npOpenTimer:stop(); self.npOpenTimer = nil end
	if self.brettIgjen then self.brettIgjen:stop(); self.brettIgjen = nil end
	_frigjorEgneFlisFlater(self.allTiles)
	self.allTiles, self.tiles = {}, {}
	if self.statusSurf then pcall(function() self.statusSurf:release() end); self.statusSurf = nil end
	self.window = nil
	return true
end

function openSettings(self)
	local window = Window("text_list", self:string("TILEFAV_SETTINGS"), "settingstitle")
	window:addWidget(SimpleMenu("menu", { {
		text  = self:string("TILEFAV_ALARM"),
		style = "item_choice",
		check = Checkbox("checkbox", function(_, paa)
			self:getSettings()["alarm"] = paa and 1 or 0
			self:storeSettings()
		end, self:getSettings()["alarm"] == 1),
	}, {
		text  = self:string("TILEFAV_FASTE"),
		style = "item_choice",
		check = Checkbox("checkbox", function(_, paa)
			self:getSettings()["faste"] = paa and 1 or 0
			self:storeSettings()
		end, self:getSettings()["faste"] == 1),
	}, {
		text  = self:string("TILEFAV_BARN"),
		style = "item_choice",
		check = Checkbox("checkbox", function(_, paa)
			self:getSettings()["barn"] = paa and 1 or 0
			self:storeSettings()
		end, tonumber(self:getSettings()["barn"]) == 1),
	} }))
	self:tieAndShowWindow(window)
	return window
end

function _isLocked(self)
	if self:_rett("lock_menu") == 1 then return true end
	if self.trmActive then
		return self.lockMenu == true
	end
	return tonumber(self:getSettings()["barn"]) == 1
end

------------------------------------------------------------------------
-- Rettigheter (TRM Rettigheter): menylås, skjult Innstillinger, apper
------------------------------------------------------------------------

function _rett(self, k)
	if self.rights == nil then
		local lagret = self:getSettings()["trm_rights"]
		self.rights = type(lagret) == "table" and lagret or {}
	end
	local v = tonumber(self.rights[k])
	if v == nil then return NOYTRAL[k] end
	return v
end

-- Uten forbindelse beholdes siste lagrede rettigheter. Svarer serveren uten «trm rights»
-- (annen server eller pluginen mangler), slippes alle låser.
function _hentRettigheter(self)
	local server = self:_server()
	if not server then return end
	local mac = _egenMac() or (self.player and self.player:getId())
	if not mac then return end
	server:userRequest(function(chunk, err)
		if err or not chunk then return end
		local d = chunk.data
		local ny = {}
		if type(d) == "table" and d.server_id then
			for _, k in ipairs(RETT_FELT) do ny[k] = tonumber(d[k]) or NOYTRAL[k] end
			ny.server_id = tostring(d.server_id)
			ny.cap = tonumber(d.cap)   -- gjeldende volumtak (dag eller natt), lagres ikke som endring
		else
			-- To tomme svar på rad før låsene slippes (rett etter en Lyrion-omstart kan svaret mangle)
			jiveMain._trmTomme = (jiveMain._trmTomme or 0) + 1
			if jiveMain._trmTomme < 2 then return end
			for _, k in ipairs(RETT_FELT) do ny[k] = NOYTRAL[k] end
			ny.server_id = ""
		end
		if ny.server_id ~= "" then jiveMain._trmTomme = 0 end
		local ok, e = pcall(self._settRettigheter, self, ny)
		if not ok then log:error("TileFavorites rettigheter: ", tostring(e)) end
	end, mac, { "trm", "rights" })
end

function _settRettigheter(self, ny)
	local gammel = {}
	for _, k in ipairs(RETT_FELT) do gammel[k] = self:_rett(k) end
	local gammelId = self.rights and self.rights.server_id
	self.rights = ny

	local endret, appEndret = (gammelId ~= ny.server_id), false
	for _, k in ipairs(RETT_FELT) do
		if gammel[k] ~= ny[k] then
			endret = true
			if string.find(k, "^app_") then appEndret = true end
		end
	end
	if endret then
		self:getSettings()["trm_rights"] = ny
		self:storeSettings()
	end
	self:_brukSkjulInnstillinger()
	if appEndret and self.window and self.trmActive then self:_loadBoardOrFavorites() end
end

-- hide_settings: ta Innstillinger og Mine funksjoner ut av hjem-menyen, og sett dem inn igjen
function _brukSkjulInnstillinger(self)
	if not (jiveMain and jiveMain.getMenuTable) then return end
	local skjul = self:_rett("hide_settings") == 1
	-- Lagres på jiveMain: appleten frigjøres når flisbrettet lukkes, men menypunktene må kunne hentes igjen
	jiveMain._trmSkjult = jiveMain._trmSkjult or {}
	local lager = jiveMain._trmSkjult
	for _, id in ipairs(SKJUL_ID) do
		local ok, e = pcall(function()
			if skjul and not lager[id] then
				local item = jiveMain:getMenuTable()[id]
				if item then
					lager[id] = item
					jiveMain:removeItem(item)
					log:warn("TileFavorites: skjuler ", id)
				end
			elseif not skjul and lager[id] then
				local item = lager[id]
				lager[id] = nil
				item.node = SKJUL_NODE[id] or item.node
				jiveMain:addItem(item)
				log:warn("TileFavorites: viser ", id, " igjen")
			end
		end)
		if not ok then log:error("TileFavorites skjul ", id, ": ", tostring(e)) end
	end
end

-- Skal flisa vises med gjeldende rettigheter? (manglende nøkkel = vises)
function _flisTillatt(self, kind, ref, pocketAcc)
	if kind == "resume_pc" or (kind == "app" and ref == "pocket") then
		return pocketAcc ~= "" and self:_rett("app_pocketcasts") ~= 0
	end
	if kind == "resume_st" or kind == "st_book" or (kind == "app" and ref == "storytel") then
		return self:_rett("app_storytel") ~= 0
	end
	if kind == "nrk_live" or kind == "nrk_pod" or (kind == "app" and ref == "nrk") then
		return self:_rett("app_nrkradio") ~= 0
	end
	return true
end

function _effectiveMaxVol(self)
	local maks = self.maxVol or 100
	-- Volumtaket fra TRM Rettigheter (dag/natt) gjelder også Vol + på flisbrettet
	local tak = self.rights and tonumber(self.rights.cap)
	if tak then maks = math.min(maks, tak) end
	if tonumber(self:getSettings()["barn"]) == 1 then
		return math.min(60, maks)
	end
	return maks
end

function _barnSlipp(self)
	if not self.barnTimer then return end
	self.barnTimer:stop()
	self.barnTimer = nil
	self:_updateStatusText()
end

function _barnNed(self)
	self:_barnSlipp()
	self:_setStatusText(_T(self, "TILEFAV_HOLD_HOME_MENU"))
	self.barnTimer = Timer(LOCK_HOLD_MS, function()
		self.barnTimer = nil
		self:_goHome()
	end, true)
	self.barnTimer:start()
end

function openScreensaver(self)
	appletManager:callService("deactivateScreensaver")
	appletManager:callService("restartScreenSaverTimer")
	local p = Player:getCurrentPlayer()
	if not p then return false end
	if self.window and Framework:isCurrentWindow(self.window) then return false end
	-- Keep NowPlaying on top while playing or paused when opened from a tile
	local topp = Framework.windowStack and Framework.windowStack[1]
	local pst = p.getPlayerStatus and p:getPlayerStatus()
	local pmode = (pst and pst.mode) or (self.status and self.status.mode)
	local npInst = appletManager:getAppletInstance("NowPlaying")
	local toppStyle = (topp and topp.getStyle and tostring(topp:getStyle() or "")) or ""
	if topp and (pmode == "play" or pmode == "pause") and ((npInst and npInst.window == topp) or string.find(toppStyle, "^nowplaying") ~= nil or toppStyle == "trm_np" or toppStyle == "trm_seek") then
		return false
	end
	if self.window and Framework:isWindowInStack(self.window) then
		self.window:hide(Window.transitionNone)
	end
	appletManager:loadApplet("TileFavorites"):showGrid()
	return false
end

local function _nattskjermNaa()
	local ok, natt = pcall(appletManager.callService, appletManager, "nattskjermNaa")
	return ok and natt == true
end

function showGrid(self)
	FIXED = self:getSettings()["faste"] == 1 and FASTE or nil
	self.player = Player:getCurrentPlayer()

	local sw, sh = Framework:getScreenSize()
	self.sw, self.sh = sw, sh

	self.fontLabel  = _font(14)
	self.fontSub    = _font(11)
	self.fontLabelLiten = _font(12)
	self.fontStatus = _font(16)
	self.fontBadge  = _font(17)
	self.fontTag    = _font(20)
	self.fontBig    = _font(36)

	self:_computeLayout()

	local window = Window("tilefav")
	window:setShowFrameworkWidgets(false)
	-- Allow Touch's configured ScreenSavers (whenPlaying, whenStopped, whenOff) and night dimming
	window:setAllowScreensaver(true)
	self.window = window

	self.canvas = Canvas("debug_canvas", function(screen)
		local ok, err = pcall(self._render, self, screen)
		if not ok then log:error("TileFavorites render: ", tostring(err)) end
	end)
	window:addWidget(self.canvas)

	self:_addListeners(window)

	self.pollTimer = Timer(POLL_MS, function()
		self:_requestStatus()
	end)
	self.favTimer = Timer(BOARD_RELOAD_MS, function() self:_loadBoardOrFavorites() end)

	-- Rettighetene hentes også når flisbrettet ikke vises (skjult Innstillinger gjelder hjem-menyen)
	self:_brukSkjulInnstillinger()
	self:_ensureLockHomeGuard()
	-- Timeren ligger på jiveMain og lever videre når appleten frigjøres; den henter appleten på nytt
	if jiveMain._trmRettTimer then jiveMain._trmRettTimer:stop() end
	jiveMain._trmRettTimer = Timer(RIGHTS_MS, function()
		pcall(function() appletManager:loadApplet("TileFavorites"):_hentRettigheter() end)
	end)
	jiveMain._trmRettTimer:start()

	jnt:subscribe(self)

	self:_setStatusText(_T(self, "TILEFAV_LOADING_TILES"))
	self:tieAndShowWindow(window)
	return window
end

function _redraw(self)
	if self.window then self.window:reDraw() end
end

function _computeLayout(self)
	local cols = self.cols or 4
	local rows = self.rows or 2
	local gridH = self.sh - BAR_H
	local tw = math.floor((self.sw - GAP * (cols + 1)) / cols)
	local th = math.floor((gridH - GAP * (rows + 1)) / rows)

	self.rects = {}
	for r = 0, rows - 1 do
		for c = 0, cols - 1 do
			table.insert(self.rects, {
				x = GAP + c * (tw + GAP),
				y = GAP + r * (th + GAP),
				w = tw,
				h = th,
			})
		end
	end

	self.alarmRect = nil
	if not self.trmActive and self:getSettings()["alarm"] == 1 and #self.rects >= cols then
		self.alarmRect = table.remove(self.rects, cols)
	end

	self.imgSize = tw .. "x" .. (tw * 2)

	local by, bh = self.sh - BAR_H + 4, BAR_H - 8
	local bw = 48
	self.btnPlus  = { x = self.sw - bw - GAP,        y = by, w = bw, h = bh }
	self.btnMinus = { x = self.btnPlus.x - bw - GAP, y = by, w = bw, h = bh }

	local right = self.btnMinus.x - GAP
	self.btnStop = { x = right - 46, y = by, w = 46, h = bh }
	self.btnPage = { x = right - 54, y = by, w = 54, h = bh }
	self.btnPagePlay = { x = self.btnStop.x - GAP - 54, y = by, w = 54, h = bh }

	self.btnHome = { x = GAP, y = by, w = 48, h = bh }
	self.textX   = self.btnHome.x + self.btnHome.w + GAP + 2
	self:_applyBarLayout()
end

function _stopVisible(self)
	local st = self.status or {}
	return st.mode == "play" or st.mode == "pause"
end

function _pageBtnRect(self)
	if (self.totalPages or 1) <= 1 then return nil end
	return self:_stopVisible() and self.btnPagePlay or self.btnPage
end

function _applyBarLayout(self)
	local rightEdge = self.btnMinus.x - GAP
	local pb = self:_pageBtnRect()
	if pb then
		rightEdge = pb.x - GAP
	elseif self:_stopVisible() then
		rightEdge = self.btnStop.x - GAP
	end
	local nw = math.max(80, rightEdge - self.textX)
	if nw ~= self.textMaxW then
		self.textMaxW = nw
		self.statusDirty = true
	end
end

------------------------------------------------------------------------
-- Hendelser & Trykk / Sveip mellom sider
------------------------------------------------------------------------

function _addListeners(self, window)
	window:addListener(EVENT_WINDOW_ACTIVE, function()
		self:_loadBoardOrFavorites()
		self:_requestStatus()
		self.pollTimer:start()
		self.favTimer:start()
		return EVENT_UNUSED
	end)

	window:addListener(EVENT_WINDOW_INACTIVE, function()
		self.pollTimer:stop()
		self.favTimer:stop()
		return EVENT_UNUSED
	end)

	for _, n in ipairs({ "back", "go_home", "go_home_or_now_playing", "go_now_playing",
		"go_now_playing_or_playlist", "go_alarms", "go_settings", "go_search", "go_favorites", "go_playlist" }) do
		pcall(function()
			window:addActionListener(n, self, function(s)
				if n == "go_settings" and s:_rett("hide_settings") == 1 then return EVENT_CONSUME end
				return s:_isLocked() and EVENT_CONSUME or EVENT_UNUSED
			end)
		end)
	end

	window:addListener(EVENT_MOUSE_DOWN, function(event)
		local x, y = event:getMouse()
		self.downX, self.downY = x, y
		self.swiped = false
		self.heldExit = false
		if self:_isLocked() and x >= self.btnHome.x and x < self.btnHome.x + self.btnHome.w and y >= self.btnHome.y - 4 then
			self:_barnNed()
			return EVENT_CONSUME
		end
		self.pressed = self:_hitTile(x, y)
		if not self.pressed and self.alarmRect and _inside(self.alarmRect, x, y) then
			self.pressed = "alarm"
		end
		self:_redraw()
		return EVENT_CONSUME
	end)

	window:addListener(EVENT_MOUSE_DRAG, function(event)
		local x, y = event:getMouse()
		if self.barnTimer then
			if x > self.btnHome.x + self.btnHome.w + 12 or y < self.btnHome.y - 16 then self:_barnSlipp() end
		end
		if self.downX and not self.swiped and y < self.sh - BAR_H and (self.totalPages or 1) > 1 then
			local dx = x - self.downX
			if math.abs(dx) > 70 then
				self.swiped = true
				self.pressed = nil
				self:_flipPage(dx < 0 and 1 or -1)
			end
		end
		return EVENT_CONSUME
	end)

	window:addListener(EVENT_MOUSE_UP, function()
		self:_barnSlipp()
		if self.pressed then
			self.pressed = nil
			self:_redraw()
		end
		return EVENT_CONSUME
	end)

	window:addListener(EVENT_MOUSE_HOLD, function(event)
		local x, y = event:getMouse()
		if self:_inStatusArea(x, y) and not self:_isLocked() then
			self.heldExit = true
			self:_goHome()
		end
		return EVENT_CONSUME
	end)

	window:addListener(EVENT_MOUSE_PRESS, function(event)
		if self.swiped or self.heldExit then
			self.swiped = false
			self.heldExit = false
			return EVENT_CONSUME
		end
		local x, y = event:getMouse()
		local ok, err = pcall(self._onTap, self, x, y)
		if not ok then log:error("TileFavorites tap: ", tostring(err)) end
		return EVENT_CONSUME
	end)
end

function _inStatusArea(self, x, y)
	return y >= self.sh - BAR_H and x >= self.textX and x < self.textX + (self.textMaxW or 200)
end

function _flipPage(self, delta)
	if (self.totalPages or 1) <= 1 then return end
	self.page = (self.page + delta) % self.totalPages
	if self.page < 0 then self.page = self.totalPages - 1 end
	self:_sliceCurrentPage()
	self:_redraw()
end

-- Prevent hold-back (go_home) on stock NowPlaying from escaping to the unlocked Home menu on locked profiles
function _ensureLockHomeGuard(self)
	if not (jiveMain and Framework and Framework.addActionListener) then return end
	if jiveMain._trmLockHomeGuard then return end
	jiveMain._trmLockHomeGuard = true
	for _, act in ipairs({ "go_home", "go_home_or_now_playing" }) do
		pcall(function()
			Framework:addActionListener(act, self, function()
				local ok, locked = pcall(function()
					local tf = appletManager:loadApplet("TileFavorites")
					return tf and tf:_isLocked()
				end)
				if ok and locked then
					pcall(function()
						local tf = appletManager:loadApplet("TileFavorites")
						if tf.window and Framework:isWindowInStack(tf.window) then
							tf.window:moveToTop()
							local np = appletManager:getAppletInstance("NowPlaying")
							if np and np.window and Framework:isWindowInStack(np.window) then
								np.window:hide(Window.transitionNone)
							end
						else
							tf:showGrid()
						end
					end)
					return EVENT_CONSUME
				end
				return EVENT_UNUSED
			end, -10)
		end)
	end
end

function _goHome(self)
	self:_cancelNpOpen()
	if jiveMain and jiveMain.goHome then
		jiveMain:goHome()
	elseif self.window then
		self.window:hide(Window.transitionNone)
	end
end

------------------------------------------------------------------------
-- Henting av TRM 2.0-flisbrett fra Pi (med v1-fallback)
------------------------------------------------------------------------

-- Brett, profil og «siste bok» hører til den fysiske Touch-en, også når den styrer en annen spiller.
-- Avspilling og volum går fortsatt til spilleren som er valgt (self.player).
function _egenMac()
	local lp = Player:getLocalPlayer()
	return lp and lp:getId() or nil
end

function _server(self)
	self.player = Player:getCurrentPlayer() or self.player
	local s = self.player and self.player:getSlimServer()
	-- Ingen kall mens Lyrion starter på nytt eller forbindelsen er borte (punkt 6)
	if s and s.isConnected and not s:isConnected() then return nil end
	return s
end

function _loadBoardOrFavorites(self)
	local server = self:_server()
	if not server then
		-- Behold flisene som står, og prøv igjen om litt
		if not self.trmActive then self:_setStatusText(_T(self, "TILEFAV_WAITING_LYRION")) end
		self:_proevBrettIgjen()
		return
	end

	local pid = self.player and self.player:getId() or ""
	self:_hentRettigheter()
	server:userRequest(function(chunk, err)
		local d = (not err and chunk and chunk.data) or nil
		if d and tonumber(d.count) and tonumber(d.count) > 0 and type(d.tiles_loop) == "table" then
			self.brettFeil = 0
			local ok, e = pcall(self._onTrmBoard, self, server, d)
			if not ok then log:error("onTrmBoard: ", tostring(e)) end
		elseif self.trmActive or (self.brettFeil or 0) < 4 then
			-- TRM-pluginen svarer ikke ennå (Lyrion starter, eller Touch-en er på Roon): behold flisene
			self.brettFeil = (self.brettFeil or 0) + 1
			self:_proevBrettIgjen()
		else
			-- Tilbakefall til vanlige Lyrion-favoritter hvis TRM-pluginen ikke finnes
			self:_loadLegacyFavorites(server)
		end
	end, pid, { "trm", "board", "mac:" .. tostring(_egenMac() or pid) })
end

function _proevBrettIgjen(self)
	if self.brettIgjen then return end
	self.brettIgjen = Timer(8000, function()
		self.brettIgjen = nil
		if self.window then self:_loadBoardOrFavorites() end
	end, true)
	self.brettIgjen:start()
end

function _onTrmBoard(self, server, d)
	self.trmActive = true
	local g = tostring(d.grid or "4x2")
	local nc, nr = 4, 2
	if g == "3x2" then nc, nr = 3, 2
	elseif g == "2x2" then nc, nr = 2, 2 end

	self.maxVol   = tonumber(d.max_vol) or 100
	self.lockMenu = (tonumber(d.lock_menu) == 1)
	self.roonIp   = tostring(d.roon_ip or "")

	if nc ~= self.cols or nr ~= self.rows or self.alarmRect ~= nil then
		self.cols, self.rows = nc, nr
		self:_computeLayout()
	end

	-- Fliser for apper som er slått av i rettighetene (eller Pocket Casts uten konto) vises ikke
	local raw = {}
	local pocketAcc = tostring(d.pocket_acc or "")
	for _, it in ipairs(d.tiles_loop or {}) do
		if self:_flisTillatt(tostring(it.kind or "app"), tostring(it.ref or ""), pocketAcc) then
			table.insert(raw, it)
		end
	end
	local perPage = math.max(1, #self.rects)
	self.totalPages = math.max(1, math.ceil(#raw / perPage))
	if self.page >= self.totalPages then self.page = 0 end

	local built = {}
	for _, it in ipairs(raw) do
		local t = {
			id       = "trm_" .. tostring(it.idx or (#built + 1)),
			kind     = tostring(it.kind or "app"),
			ref      = tostring(it.ref or ""),
			acc      = tostring(it.acc or ""),
			url      = it.url,
			name     = tostring(it.name or _T(self, "TILEFAV_TILE_DEFAULT")),
			sub      = tostring(it.sub or ""),
			image    = it.image,
			colorNum = tonumber(it.color) or C_TILE,
		}
		-- Bruk eksisterende glass-kort for kjente kanaler / vekkerklokke hvis det finnes!
		if t.kind == "app" and t.ref == "alarm" then
			t.card = _logo("_vekkerklokke")
		else
			t.card = _logo(_slug(t.name)) or _logo(_slug(t.ref))
		end
		if t.image and (t.kind == "resume_st" or t.kind == "st_book" or t.kind == "resume_pc") then
			t.card = nil
		end
		if _egetOmslag(t) then t.card = nil end
		if not t.card then t.merke = _merkeFor(t.url, t.kind) end
		-- Ingen eget kort og ikke noe bilde: bruk glasskortet for flistypen (aldri en flat fargeboks)
		if not t.card and not (t.image and t.image ~= "") then
			t.card = _logo("_k_" .. t.kind)
		end

		local badge = _appBadgeText(self, t.kind, t.ref)
		if badge then
			t.tagSurf = Surface:drawText(self.fontTag, C_TEXT, badge)
		else
			local first = string.match(t.name, "^[%z\1-\127\192-\255][\128-\191]*") or "?"
			t.letterSurf = Surface:drawText(self.fontBig, C_TEXT, string.upper(first))
		end
		if t.sub and t.sub ~= "" then
			t.subSurf = Surface:drawText(self.fontSub, 0xE2E8F0FF, _fit(self.fontSub, t.sub, self.rects[1].w - 14))
		end
		-- Fortsett-fliser: omslaget viser hvilken bok eller episode, etiketten sier hva flisa gjør
		local etikett = t.name
		if t.kind == "resume_st" and t.image and t.image ~= "" then etikett = _T(self, "TILEFAV_RESUME_AUDIOBOOK")
		elseif t.kind == "resume_pc" and t.image and t.image ~= "" then etikett = _T(self, "TILEFAV_RESUME_PODCAST") end
		t.labelSurf = self:_labelSurf(etikett)

		local old = self:_findOldTile(t)
		if not t.card then
			if old and old.img then
				t.img = old.img
			elseif t.image then
				self:_fetchImage(server, t)
			end
		end
		table.insert(built, t)
	end

	local gamleFliser = self.allTiles
	self.allTiles = built
	_frigjorEgneFlisFlater(gamleFliser)
	self:_sliceCurrentPage()
	self:_applyBarLayout()
	self:_matchPlaying()
	self:_updateStatusText()
	self:_redraw()
end

function _sliceCurrentPage(self)
	local perPage = math.max(1, #self.rects)
	local startIdx = self.page * perPage + 1
	local pageList = {}
	for i = startIdx, math.min(#self.allTiles, startIdx + perPage - 1) do
		table.insert(pageList, self.allTiles[i])
	end
	self.tiles = pageList
end

function _loadLegacyFavorites(self, server)
	self.trmActive = false
	if FIXED then
		local items = {}
		for i, t in ipairs(FIXED.tiles) do
			items[i] = { id = "fast" .. i, kind = "lms_fav", name = t.name or _T(self, "TILEFAV_TILE_DEFAULT"), url = t.url, isaudio = 1 }
		end
		self:_setLegacyTiles(server, items)
		return
	end
	server:userRequest(function(chunk, err)
		if err or not chunk or not chunk.data then return end
		self:_setLegacyTiles(server, chunk.data.loop_loop or {})
	end, self.player and self.player:getId(), { "favorites", "items", 0, 50, "want_url:1" })
end

function _setLegacyTiles(self, server, items)
	local out = {}
	for _, it in ipairs(items) do
		if #out >= #self.rects then break end
		if tonumber(it.isaudio) == 1 then
			local t = {
				id       = tostring(it.id),
				kind     = "lms_fav",
				name     = tostring(it.name or ""),
				url      = it.url,
				image    = it.image,
				colorNum = C_TILE,
			}
			t.labelSurf  = self:_labelSurf(t.name)
			local first  = string.match(t.name, "^[%z\1-\127\192-\255][\128-\191]*") or "?"
			t.letterSurf = Surface:drawText(self.fontBig, C_DIM, string.upper(first))
			t.card       = _logo(_slug(t.name))
			if _egetOmslag(t) then t.card = nil end
			if not t.card then t.merke = _merkeFor(t.url, t.kind) end
			if not t.card and t.image then self:_fetchImage(server, t) end
			table.insert(out, t)
		end
	end
	local gamleFliser = self.allTiles
	self.allTiles   = out
	_frigjorEgneFlisFlater(gamleFliser)
	self.totalPages = 1
	self.page       = 0
	self.tiles      = out
	self:_redraw()
end

function _findOldTile(self, t)
	for _, o in ipairs(self.allTiles or {}) do
		if o.image and o.image == t.image then return o end
	end
	return nil
end

function _labelSurf(self, name)
	local maxw = self.rects[1].w - 8
	local tekst = _kortNavn(name)
	if self.fontLabel:width(tekst) <= maxw then
		return Surface:drawText(self.fontLabel, C_TEXT, tekst)
	end
	return Surface:drawText(self.fontLabelLiten, C_TEXT, _fit(self.fontLabelLiten, tekst, maxw))
end

function _fetchImage(self, server, tile)
	local image = tile.image
	if not image or image == "" then return end
	if not string.find(image, "^/") and not string.find(image, "^http") then
		image = "/" .. image
	end
	local holder = {}
	holder.setValue = function(_, img)
		tile.img = img
		self:_redraw()
	end
	holder.getImage = function() return tile.img end
	pcall(function() server:fetchArtwork(image, holder, self.imgSize) end)
end

------------------------------------------------------------------------
-- Spillerstatus
------------------------------------------------------------------------

function _requestStatus(self)
	if self.statusQueued then return end
	self.statusQueued = true
	Timer(STATUS_COALESCE_MS, function()
		self.statusQueued = false
		self:_fetchStatus()
	end, true):start()
end

function _fetchStatus(self)
	local server = self:_server()
	if not server or not self.player then return end
	server:userRequest(function(chunk, err)
		if err or not chunk or not chunk.data then return end
		local ok, e = pcall(self._onStatus, self, chunk.data)
		if not ok then log:error("TileFavorites status: ", tostring(e)) end
	end, self.player:getId(), { "status", "-", 1, "tags:aluN" })
end

function _onStatus(self, d)
	local st = self.status
	local wasPlaying = (st.mode == "play")
	st.mode = d.mode
	if wasPlaying and st.mode ~= "play" then
		self:_restartScreensaverTimer()
	end
	st.volume = tonumber(d["mixer volume"])
	st.ts     = d.playlist_timestamp

	local cur = d.playlist_loop and d.playlist_loop[1] or {}
	st.url    = cur.url
	st.title  = cur.title or d.current_title
	st.artist = cur.artist
	st.remote = cur.remote_title or (d.remoteMeta and d.remoteMeta.remote_title)

	if self.waitingForTs and st.ts and st.ts ~= self.tsBeforeTap then
		self.ourTs = st.ts
		self.waitingForTs = false
	end

	self:_matchPlaying()
	self:_applyBarLayout()
	self:_updateStatusText()
	self:_redraw()
end

function _matchPlaying(self)
	local st = self.status
	self.playingIdx = nil
	if st.mode ~= "play" and st.mode ~= "pause" then return end

	for i, t in ipairs(self.tiles) do
		if t.url and st.url and t.url == st.url then
			self.playingIdx = i
			break
		end
		if self.lastTapped and self.lastTapped.id == t.id then
			self.playingIdx = i
			break
		end
	end

	if self.playingIdx and self.startingIdx == self.playingIdx and st.mode == "play" then
		self.startingIdx = nil
	end
end

function _updateStatusText(self)
	local st = self.status
	if self.volumeShownUntil and os.time() <= self.volumeShownUntil and st.volume then
		self:_setStatusText(_T(self, "TILEFAV_VOLUME_PCT", tostring(st.volume)))
		return
	end
	if self.startingIdx then
		if os.time() - (self.startedAt or 0) <= STARTING_TIMEOUT then
			local t = self.tiles[self.startingIdx]
			self:_setStatusText(_T(self, "TILEFAV_STARTING", t and t.name or ""))
			return
		end
		self.startingIdx = nil
	end
	if st.mode == "play" then
		local title = st.title or st.remote or _T(self, "TILEFAV_PLAYING")
		if st.artist and st.artist ~= "" and st.artist ~= title then
			title = title .. " - " .. st.artist
		end
		self:_setStatusText(title, true)
	elseif st.mode == "pause" then
		self:_setStatusText(_T(self, "TILEFAV_PAUSED_HINT"))
	else
		self:_setStatusText(_T(self, "TILEFAV_TAP_TILE_HINT"))
	end
end

function _setStatusText(self, text, playing)
	self.statusPlaying = playing
	if text == self.statusText and not self.statusDirty then return end
	self.statusText = text
	self.statusDirty = false
	if self.fontStatus then
		local maxw = self.textMaxW or 200
		local narrow = maxw < 155
		local font = narrow and self.fontLabel or self.fontStatus
		self.statusNarrow = narrow
		if self.statusSurf then pcall(function() self.statusSurf:release() end); self.statusSurf = nil end
		self.statusSurf = Surface:drawText(font, C_TEXT,
			_fit(font, text, maxw - ((playing and not narrow) and 22 or 0)))
	end
	self:_redraw()
end

function notify_playerModeChange(self, player)
	if player == self.player then self:_requestStatus() end
end
function notify_playerTrackChange(self, player)
	if player == self.player then self:_requestStatus() end
end
function notify_playerPlaylistChange(self, player)
	if player == self.player then self:_requestStatus() end
end
function notify_playerCurrent(self, player)
	if player and player ~= self.player then
		self.player = player
		self:_requestStatus()
	end
end

------------------------------------------------------------------------
-- Trykkhåndtering (Apper, Fortsett, Kanaler, Spiller Nå)
------------------------------------------------------------------------

function _hitTile(self, x, y)
	for i, r in ipairs(self.rects) do
		if x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h then
			return i
		end
	end
	return nil
end

function _tooSoon(self)
	local now = Framework:getTicks()
	if now - self.lastAction < DEBOUNCE_MS then return true end
	self.lastAction = now
	return false
end

function _refreshAfter(self, ...)
	for _, ms in ipairs({ ... }) do
		Timer(ms, function() self:_requestStatus() end, true):start()
	end
end

function _openAlarm(self)
	self:_cancelNpOpen()
	if self:_isLocked() then
		self:_setStatusText(_T(self, "TILEFAV_LOCKED_PROFILE"))
		return
	end
	local item = jiveMain and jiveMain.getMenuTable and jiveMain:getMenuTable()[ALARM_MENU_ID]
	if item and item.callback then
		Framework:playSound("JUMP")
		item.callback(nil, nil, true)
	elseif Framework.pushAction then
		Framework:pushAction("go_alarms")
	end
end

function _openTrmApp(self, fnName, arg1)
	local ok, err = pcall(function()
		local app = appletManager:loadApplet("TrmApp")
		if app and app[fnName] then
			app[fnName](app, arg1)
		end
	end)
	if not ok then
		log:error("TrmApp open error: ", tostring(err))
		self:_setStatusText(_T(self, "TILEFAV_OPEN_APP_ERR"))
	end
end

-- Ingen fliser eller knapper i 600 ms etter at en skjermsparer er lukket
local SPERRE_ETTER_SS_MS = 600
function _rettEtterSkjermsparer(self)
	local t = jiveMain and jiveMain._trmSsLukket
	return t and (Framework:getTicks() - t) < SPERRE_ETTER_SS_MS
end

function _cancelNpOpen(self)
	if self.npOpenTimer then
		self.npOpenTimer:stop()
		self.npOpenTimer = nil
	end
end

local function _hasPlayableTrack(player)
	if not player then return false end
	local okL, lineIn = pcall(appletManager.callService, appletManager, "isLineInActive")
	if okL and lineIn then return true end
	local sz = player.getPlaylistSize and player:getPlaylistSize()
	return (tonumber(sz) or 0) > 0
end

-- Open Touch's stock NowPlaying window above TileFavorites so Back (<) returns to the tiles
function _openOriginalNowPlaying(self, waitNewTrack)
	self:_cancelNpOpen()
	local function showNow()
		if self.window and not Framework:isWindowInStack(self.window) then return end
		pcall(appletManager.callService, appletManager, "goNowPlaying", Window.transitionPushLeft, false)
	end
	local p = Player:getCurrentPlayer() or self.player
	if waitNewTrack ~= true and _hasPlayableTrack(p) then
		showNow()
		return
	end
	local tries = 0
	self.npOpenTimer = Timer(200, function()
		tries = tries + 1
		local top = Framework.windowStack and Framework.windowStack[1]
		if not self.window or (top and top ~= self.window and not top.transient and not top.alwaysOnTop) then
			self:_cancelNpOpen()
			return
		end
		local curP = Player:getCurrentPlayer() or self.player
		if _hasPlayableTrack(curP) then
			self:_cancelNpOpen()
			showNow()
		elseif tries >= 25 then
			self:_cancelNpOpen()
		end
	end)
	self.npOpenTimer:start()
end

function _onTap(self, x, y)
	if self:_rettEtterSkjermsparer() then return end
	local pb = self:_pageBtnRect()
	if self.alarmRect and _inside(self.alarmRect, x, y) then
		if not self:_tooSoon() then self:_openAlarm() end
	elseif _inside(self.btnHome, x, y) then
		if not self:_isLocked() then self:_goHome() end
	elseif _inside(self.btnMinus, x, y) then
		self:_volume(-5)
	elseif _inside(self.btnPlus, x, y) then
		self:_volume(5)
	elseif pb and _inside(pb, x, y) then
		self:_flipPage(1)
	elseif self:_stopVisible() and _inside(self.btnStop, x, y) then
		if not self:_tooSoon() then self:_stop() end
	elseif self:_inStatusArea(x, y) and self:_stopVisible() then
		-- Tap status bar while playing/paused -> open Touch's stock NowPlaying screen
		self:_openOriginalNowPlaying(false)
	else
		local i = self:_hitTile(x, y)
		if i and self.tiles[i] and not self:_tooSoon() then
			self:_tileTapped(i)
		end
	end
end

function _markStarting(self, i, tile)
	self.lastTapped   = { id = tile.id, name = tile.name, url = tile.url }
	self.startingIdx  = i
	self.startedAt    = os.time()
	self.tsBeforeTap  = self.status.ts
	self.waitingForTs = true
	self.ourTs        = nil
	self:_updateStatusText()
	self:_redraw()
	self:_refreshAfter(1500, 4500)
end

function _tileTapped(self, i)
	self:_cancelNpOpen()
	local tile = self.tiles[i]
	local kind = tile.kind or "lms_fav"

	-- App-fliser åpner skjermen direkte
	if kind == "app" then
		if tile.ref == "alarm" then
			self:_openAlarm()
		elseif tile.ref == "roon" then
			self:_openTrmApp("openRoonMode", self.roonIp)
		else
			self:_openTrmApp("trmOpenApp", tile.ref)
		end
		return
	end

	-- Lyrion-apper (Spotty, Radio Paradise, TIDAL osv.) åpnes i Touch-ens vanlige meny
	if kind == "lms_app" then
		appletManager:callService("browserActionRequest", nil, {
			text    = tile.name,
			window  = { text = tile.name },
			actions = { go = { cmd = { tile.ref, "items" }, params = { menu = tile.ref } } },
		}, function(step)
			-- Uten denne viser SlimBrowser (9.0.1) aldri vinduet
			log:warn("TileFavorites: app-meny lastet: ", tostring(tile.ref))
		end)
		return
	end

	-- If an audio tile is already playing, open Touch's stock NowPlaying screen (Stop is on btnStop)
	if self.playingIdx == i and self.status.mode == "play" then
		self:_openOriginalNowPlaying(false)
		return
	end

	local server = self:_server()
	local pid    = self.player and self.player:getId()
	if not server or not self.player then return end

	self:_markStarting(i, tile)

	if kind == "resume_st" then
		server:userRequest(function(_, err)
			if not err then self:_openOriginalNowPlaying(true) end
		end, pid, { "trm", "st_play", "resume:1", "mac:" .. tostring(_egenMac() or pid) })
	elseif kind == "st_book" then
		local cmd = { "trm", "st_play", "id:" .. tostring(tile.ref) }
		if tile.acc and tile.acc ~= "" then table.insert(cmd, "acc:" .. tile.acc) end
		server:userRequest(function(_, err)
			if not err then self:_openOriginalNowPlaying(true) end
		end, pid, cmd)
	elseif kind == "resume_pc" then
		server:userRequest(function(_, err)
			if not err then self:_openOriginalNowPlaying(true) end
		end, pid, { "trm", "pc_play", "resume:1" })
	elseif kind == "nrk_live" then
		server:userRequest(function(_, err)
			self:_refreshAfter(1200)
			if not err then self:_openOriginalNowPlaying(true) end
		end, pid, { "trm", "nrk_play_live", "id:" .. tostring(tile.ref) })
	elseif kind == "nrk_pod" then
		server:userRequest(function(_, err)
			if not err then self:_openOriginalNowPlaying(true) end
		end, pid, { "trm", "nrk_play_ep", "pod:" .. tostring(tile.ref), "latest:1" })
	elseif tile.url and tile.url ~= "" then
		self.player:send({ "playlist", "play", tile.url, tile.name })
		self:_openOriginalNowPlaying(true)
	elseif tile.id then
		self.player:send({ "favorites", "playlist", "play", "item_id:" .. tile.id })
		self:_openOriginalNowPlaying(true)
	end
end

function _restartScreensaverTimer(self)
	if appletManager and appletManager.callService then
		pcall(appletManager.callService, appletManager, "restartScreenSaverTimer")
	end
end

function _stop(self)
	self:_cancelNpOpen()
	if not self.player then return end
	local server = self:_server()
	if server and self.trmActive then
		pcall(function() server:userRequest(function() end, self.player:getId(), { "trm", "sync_now" }) end)
	end
	self.player:send({ "stop" })
	self.status.mode = "stop"
	self:_restartScreensaverTimer()
	self.playingIdx  = nil
	self.startingIdx = nil
	self:_applyBarLayout()
	self.statusDirty = true
	self:_setStatusText(_T(self, "TILEFAV_STOPPED"))
	self:_redraw()
	self:_refreshAfter(1500)
end

function _volume(self, delta)
	if not self.player then return end
	local maxV = self:_effectiveMaxVol()
	if delta > 0 and maxV < 100 then
		local naa = tonumber(self.status.volume)
		if not naa then
			-- Ukjent volum: hent det først, ellers kan trykket gå over volumsperren
			self:_setStatusText(tostring(self:string("TILEFAV_VOLUME_WAIT")))
			self:_refreshAfter(100)
			return
		end
		if naa >= maxV then
			self:_setStatusText(_T(self, "TILEFAV_VOLUME_LIMIT", tostring(maxV)))
			return
		end
		delta = math.min(delta, maxV - naa)
	end
	local sign = delta > 0 and "+" or "-"
	self.player:send({ "mixer", "volume", sign .. math.abs(delta) })
	if self.status.volume then
		self.status.volume = math.max(0, math.min(maxV, self.status.volume + delta))
	end
	self.volumeShownUntil = os.time() + 2
	self:_updateStatusText()
	Timer(2500, function() self:_updateStatusText() end, true):start()
	self:_refreshAfter(600)
end

------------------------------------------------------------------------
-- Tegning av 480x272-skjermen
------------------------------------------------------------------------

function _render(self, screen)
	screen:filledRectangle(0, 0, self.sw, self.sh, C_BG)

	for i, r in ipairs(self.rects) do
		local t = self.tiles[i]
		if not t then
			local tom = _logo("_tom")
			if tom then
				_sized(tom, r.w, r.h - LABEL_H - 6):blit(screen, r.x, r.y)
			else
				screen:filledRectangle(r.x, r.y, r.x + r.w - 1, r.y + r.h - LABEL_H - 7, C_EMPTY)
			end
		else
			self:_drawTile(screen, i, t, r)
		end
	end

	if self.alarmRect then
		self:_drawAlarm(screen, self.alarmRect)
	end

	self:_drawBar(screen)
end

function _drawAlarm(self, screen, r)
	local cw, ch = r.w, r.h - LABEL_H - 6
	local cx, cy = r.x, r.y
	if self.pressed == "alarm" then
		cx, cy = cx + 2, cy + 2
		cw, ch = cw - 4, ch - 4
	end
	local card = _logo("_vekkerklokke")
	if card then
		_sized(card, cw, ch):blit(screen, cx, cy)
	else
		screen:filledRectangle(cx, cy, cx + cw - 1, cy + ch - 1, 0xC07A20FF)
	end
end

function _drawTile(self, screen, i, t, r)
	local playing  = (self.playingIdx == i)
	local starting = (self.startingIdx == i)
	local pressed  = (self.pressed == i)

	local cw, ch = r.w, r.h - LABEL_H - 6
	local cx, cy = r.x, r.y
	if pressed then
		cx, cy = cx + 2, cy + 2
		cw, ch = cw - 4, ch - 4
	end

	if t.card then
		_sized(t.card, cw, ch):blit(screen, cx, cy)
	elseif t.img then
		-- Omslag og bilder fyller hele kortet. Litt over midten, for tittelen på et bokomslag står ofte øverst.
		local img = t.img
		local iw, ih = img:getSize()
		if not t.fylt or t.fyltFra ~= img or t.fyltFor ~= cw then
			if t.fylt then pcall(function() t.fylt:release() end) end
			local s = math.max((cw + 1) / iw, (ch + 1) / ih)
			t.fylt, t.fyltFra, t.fyltFor = img:zoom(s, s, 1), img, cw
		end
		local fw, fh = t.fylt:getSize()
		local ox = math.max(0, math.floor((fw - cw) / 2))
		local oy = math.max(0, math.floor((fh - ch) * 0.3))
		t.fylt:blitClip(ox, oy, math.min(cw, fw), math.min(ch, fh), screen, cx, cy)
		local glass = _logo("_glass")
		if glass then _sized(glass, cw, ch):blit(screen, cx, cy) end
	else
		screen:filledRectangle(cx, cy, cx + cw - 1, cy + ch - 1, t.colorNum or C_TILE)
		if t.tagSurf then
			local lw, lh = t.tagSurf:getSize()
			local ty = t.subSurf and (cy + math.floor((ch - lh) / 2) - 8) or (cy + math.floor((ch - lh) / 2))
			t.tagSurf:blit(screen, cx + math.floor((cw - lw) / 2), ty)
			if t.subSurf then
				local sw2, _ = t.subSurf:getSize()
				t.subSurf:blit(screen, cx + math.floor((cw - sw2) / 2), ty + lh + 2)
			end
		elseif t.letterSurf then
			local lw, lh = t.letterSurf:getSize()
			t.letterSurf:blit(screen, cx + math.floor((cw - lw) / 2), cy + math.floor((ch - lh) / 2))
		end
		local glass = _logo("_glass")
		if glass then _sized(glass, cw, ch):blit(screen, cx, cy) end
	end

	if t.merke then
		local mw, mh = t.merke:getSize()
		t.merke:blit(screen, cx + cw - mw - 4, cy + ch - mh - 4)
	end

	if t.labelSurf then
		local lw, _ = t.labelSurf:getSize()
		t.labelSurf:blit(screen, r.x + math.floor((r.w - lw) / 2), r.y + r.h - LABEL_H)
	end

	if playing then
		local ring = _logo("_spiller")
		if ring then _sized(ring, cw, ch):blit(screen, cx, cy) else _box(screen, cx, cy, cw, ch, 3, C_PLAY) end
		local px, py = cx + 9, cy + ch - 27
		screen:filledCircle(px + 9, py + 9, 11, C_PLAY)
		screen:filledTrigon(px + 5, py + 3, px + 5, py + 15, px + 15, py + 9, 0x000000FF)
	elseif starting then
		local ring = _logo("_starter")
		if ring then _sized(ring, cw, ch):blit(screen, cx, cy) else _box(screen, cx, cy, cw, ch, 3, C_START) end
	end
end

function _drawBar(self, screen)
	local y0 = self.sh - BAR_H
	screen:filledRectangle(0, y0, self.sw, self.sh, C_BAR)

	-- Hjem-knapp
	local hb = self.btnHome
	screen:filledRectangle(hb.x, hb.y, hb.x + hb.w - 1, hb.y + hb.h - 1, C_BTN)
	local hx = hb.x + math.floor(hb.w / 2)
	local hy = hb.y + math.floor(hb.h / 2)
	screen:filledTrigon(hx - 13, hy - 1, hx + 13, hy - 1, hx, hy - 13, C_TEXT)
	screen:filledRectangle(hx - 9, hy - 1, hx + 9, hy + 12, C_TEXT)
	screen:filledRectangle(hx - 3, hy + 4, hx + 3, hy + 12, C_BTN)

	-- Statuslinje (trykkbar for Spiller nå!)
	local tx = self.textX
	if self.statusPlaying and not self.statusNarrow then
		local cy = y0 + math.floor(BAR_H / 2)
		screen:filledTrigon(tx, cy - 8, tx, cy + 8, tx + 13, cy, C_PLAY)
		tx = tx + 20
	end
	if self.statusSurf then
		local _, h = self.statusSurf:getSize()
		self.statusSurf:blit(screen, tx, y0 + math.floor((BAR_H - h) / 2))
	end

	-- Sideknapp (1/2 >) hvis flersidig brett
	local pb = self:_pageBtnRect()
	if pb then
		screen:filledRectangle(pb.x, pb.y, pb.x + pb.w - 1, pb.y + pb.h - 1, C_NAVY)
		local ptxt = tostring(self.page + 1) .. "/" .. tostring(self.totalPages) .. " >"
		local ps = Surface:drawText(self.fontLabel, C_TEXT, ptxt)
		local pw, ph = ps:getSize()
		ps:blit(screen, pb.x + math.floor((pb.w - pw) / 2), pb.y + math.floor((pb.h - ph) / 2))
		ps:release()
	end

	-- Stopp-knapp
	if self:_stopVisible() then
		local b = self.btnStop
		screen:filledRectangle(b.x, b.y, b.x + b.w - 1, b.y + b.h - 1, C_STOP)
		local cx = b.x + math.floor(b.w / 2)
		local cy = b.y + math.floor(b.h / 2)
		screen:filledRectangle(cx - 9, cy - 9, cx + 9, cy + 9, C_TEXT)
	end

	-- Volum - / +
	for _, b in ipairs({ self.btnMinus, self.btnPlus }) do
		screen:filledRectangle(b.x, b.y, b.x + b.w - 1, b.y + b.h - 1, C_BTN)
		local cx = b.x + math.floor(b.w / 2)
		local cy = b.y + math.floor(b.h / 2)
		screen:filledRectangle(cx - 10, cy - 2, cx + 10, cy + 2, C_TEXT)
		if b == self.btnPlus then
			screen:filledRectangle(cx - 2, cy - 10, cx + 2, cy + 10, C_TEXT)
		end
	end
end
