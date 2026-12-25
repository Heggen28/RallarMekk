--[[ English overview: TRM Touch Apps & 2-Stage Audiobook Scrubber (TrmAppApplet)
     Native 480x272 UI for NRK Radio, Storytel, Pocket Casts, 1-tap Roon switching, and
     2-stage coarse/fine seeking with instant Undo synced back to Lyrion. --]]

--[[
TrmAppApplet - Komplette apper på Squeezebox Touch (480x272) for:
  * TRM Spiller nå (kontekststyrt for Lydbok, Podkast og NRK Direkte med tidsskift)
  * TRM 2-Trinns Presisjonssøk (spol 5–20 timer + sekundpresisjon + Angre-knapp)
  * Storytel (bokhylle med bokmerker og kapitler)
  * Pocket Casts (Påbegynt, Up Next, Nye episoder, Abonnementer, Ferdig-knapp)
  * NRK Radio (Direktekanaler, Kategorier/Hørespill, Serier, Innslag og Søk)
  * Roon-modus (vipper Touch over til Roon, med 1-trykks retur til Lyrion)
--]]

local ipairs, pairs, pcall, select, tostring, tonumber, type = ipairs, pairs, pcall, select, tostring, tonumber, type

local oo            = require("loop.simple")
local math          = require("math")
local os            = require("os")
local string        = require("string")
local table         = require("jive.utils.table")

local Applet        = require("jive.Applet")
local Canvas        = require("jive.ui.Canvas")
local Font          = require("jive.ui.Font")
local Framework     = require("jive.ui.Framework")
local Group         = require("jive.ui.Group")
local Keyboard      = require("jive.ui.Keyboard")
local Label         = require("jive.ui.Label")
local Popup         = require("jive.ui.Popup")
local SimpleMenu    = require("jive.ui.SimpleMenu")
local Surface       = require("jive.ui.Surface")
local Textarea      = require("jive.ui.Textarea")
local Textinput     = require("jive.ui.Textinput")
local Timer         = require("jive.ui.Timer")
local Window        = require("jive.ui.Window")

local Player        = require("jive.slim.Player")
local SlimServer    = require("jive.slim.SlimServer")

local jnt           = jnt
local appletManager = appletManager
local jiveMain      = jiveMain

module(..., Framework.constants)
oo.class(_M, Applet)

-- Fargepalett (0xRRGGBBAA)
local C_BG       = 0x0D1117FF
local C_TOP      = 0x1E2631FF
local C_CARD     = 0x171F2AFF
local C_LINE     = 0x2B3645FF
local C_BTN      = 0x232D3BFF
local C_BLUE     = 0x0284C7FF
local C_NAVY     = 0x1E3A5FFF
local C_GREEN    = 0x16803DFF
local C_LIME     = 0x3CD070FF
local C_RED      = 0x991B1BFF
local C_AMBER    = 0xEAB308FF
local C_INDIGO   = 0x312E81FF
local C_WHITE    = 0xFFFFFFFF
local C_LIGHT    = 0xCBD5E1FF
local C_DIM      = 0x94A3B8FF
local C_SKY      = 0x7DD3FCFF

local function _font(sz)
	return Font:load("fonts/FreeSansBold.ttf", sz)
end

local function _fontReg(sz)
	local ok, f = pcall(Font.load, Font, "fonts/FreeSans.ttf", sz)
	return (ok and f) or _font(sz)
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

local function _drawTxt(screen, font, col, text, x, y, maxw, align)
	local s = maxw and _fit(font, text, maxw) or tostring(text or "")
	if s == "" then return end
	local surf = Surface:drawText(font, col, s)
	local w, h = surf:getSize()
	local dx = x
	if align == "center" and maxw then
		dx = x + math.floor((maxw - w) / 2)
	elseif align == "right" and maxw then
		dx = x + maxw - w
	end
	surf:blit(screen, dx, y)
	surf:release()
end

local function _box(screen, x, y, w, h, fillCol, borderCol)
	if fillCol then
		screen:filledRectangle(x, y, x + w - 1, y + h - 1, fillCol)
	end
	if borderCol then
		screen:rectangle(x, y, x + w - 1, y + h - 1, borderCol)
	end
end

local function _inside(b, x, y)
	return b and x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h
end

local function _fmtHMS(sec)
	sec = math.max(0, math.floor(tonumber(sec) or 0))
	local h = math.floor(sec / 3600)
	local m = math.floor((sec % 3600) / 60)
	local s = sec % 60
	if h > 0 then
		return string.format("%02d:%02d:%02d", h, m, s)
	end
	return string.format("%02d:%02d", m, s)
end

local function _T(self, key, ...)
	local s = tostring(self:string(key))
	if select('#', ...) > 0 then
		return string.format(s, ...)
	end
	return s
end

local function _fmtSigned(sec, hourUnit)
	local n = math.floor(tonumber(sec) or 0)
	local sign = n >= 0 and "+" or "-"
	local a = math.abs(n)
	local h = math.floor(a / 3600)
	local m = math.floor((a % 3600) / 60)
	local s = a % 60
	if h > 0 then return string.format("%s%d%s %02dm", sign, h, hourUnit or "t", m) end
	if m > 0 then return string.format("%s%dm %02ds", sign, m, s) end
	return string.format("%s%ds", sign, s)
end

function init(self)
	self.f11 = _font(11)
	self.f12 = _font(12)
	self.f13 = _font(13)
	self.f14 = _font(14)
	self.f16 = _font(16)
	self.f18 = _font(18)
	self.f22 = _font(22)
	self.r12 = _fontReg(12)

	self.sess = {
		active   = false,
		source   = "",
		title    = "",
		subtitle = "",
		badge    = _T(self, "TRMAPP_NOW_PLAYING"),
		pos      = 0,
		duration = 0,
		mode     = "stop",
		is_live  = false,
		channel  = "",
		lag      = 0,
		chapters = {},
		image    = nil,
	}
	self.undoPos = nil
	self.sleepMin = 0
	self.seekCoarse = 0
	self.seekFine   = 0
	self.seekDrag   = nil
end

function _player(self)
	local p = Player:getCurrentPlayer() or Player:getLocalPlayer()
	self.player = p
	return p
end

function _server(self)
	local p = self:_player()
	local s = p and p:getSlimServer()
	if s then
		local ip = s:getIpPort()
		if ip then
			local host = string.match(ip, "^([^:]+)")
			if host and host ~= self:getSettings()["roon_ip"] then
				self:getSettings()["lyrion_ip"] = host
			end
		end
	end
	return s
end

function _toast(self, msg, ms)
	local popup = Popup("toast_popup_text")
	popup:addWidget(Group("group", { text = Label("text", tostring(msg or "")) }))
	popup:showBriefly(ms or 2200, nil, Window.transitionPushPopupUp, Window.transitionPushPopupDown)
end

function _rpc(self, cmd, cb, usePlayer)
	local s = self:_server()
	if not s then
		if cb then cb(nil, _T(self, "TRMAPP_ERR_NO_LYRION")) end
		return
	end
	local pid = nil
	if usePlayer ~= false then
		local p = self:_player()
		pid = p and p:getId()
	end
	s:userRequest(function(chunk, err)
		local d = (not err and chunk and chunk.data) or nil
		if cb then
			local ok, e = pcall(cb, d, err or (d and d.error))
			if not ok then log:error("TrmApp rpc cb: ", tostring(e)) end
		end
	end, pid, cmd)
end

-- Service-innganger fra andre applets
function trmOpenApp(self, appName, arg)
	if appName == "nrk" then return self:openNrkApp() end
	if appName == "horespill" then return self:openNrkCategory("drama", _T(self, "TRMAPP_NRK_DRAMA_TITLE"), "NRK Hørespill & Drama") end
	if appName == "storytel" then return self:openStorytelApp(arg) end
	if appName == "pocket" then return self:openPocketApp(arg) end
	if appName == "roon" then return self:openRoonMode(arg) end
	if appName == "sleep" then return self:openSleepMenu() end
	return self:openNowPlaying()
end

function trmOpenNowPlaying(self)
	return self:openNowPlaying()
end

------------------------------------------------------------------------
-- 1. TRM SPILLER NÅ (480x272 Canvas med lydbok/podkast/NRK-kontroller)
------------------------------------------------------------------------

function _findCurrentChapter(chapters, pos)
	if type(chapters) ~= "table" or #chapters == 0 then return nil end
	local cur = chapters[1]
	for _, c in ipairs(chapters) do
		if pos >= (tonumber(c.start) or 0) then cur = c else break end
	end
	return cur
end

function _refreshNowPlayingData(self)
	local p = self:_player()
	if not p then return end

	self:_rpc({ "status", "-", 1, "tags:aluKd" }, function(st)
		if not st then return end
		self.sess.mode = st.mode or "stop"
		self.sess.volume = tonumber(st["mixer volume"]) or 50
		local cur = st.playlist_loop and st.playlist_loop[1] or {}
		if not self.sess.active then
			self.sess.title    = cur.title or st.current_title or _T(self, "TRMAPP_NOTHING_PLAYING")
			self.sess.subtitle = cur.artist or ""
			self.sess.badge    = "Lyrion"
			self.sess.pos      = tonumber(st.time) or 0
			self.sess.duration = tonumber(st.duration or cur.duration) or 0
		elseif self.sess.mode == "play" or self.sess.mode == "pause" then
			local t = tonumber(st.time)
			if t and t >= 0 then self.sess.pos = t end
			local d = tonumber(st.duration)
			if d and d > (self.sess.duration or 0) then self.sess.duration = d end
		end
		if self.npWindow then self.npWindow:reDraw() end
	end, true)

	self:_rpc({ "trm", "session" }, function(d)
		if not d then return end
		if tonumber(d.active) == 1 then
			self.sess.active   = true
			self.sess.source   = d.source or ""
			self.sess.title    = d.title or self.sess.title
			self.sess.subtitle = d.subtitle or ""
			self.sess.badge    = d.badge or "RallarMekk"
			self.sess.is_live  = tonumber(d.is_live) == 1
			self.sess.channel  = d.channel or ""
			self.sess.lag      = tonumber(d.lag) or 0
			if tonumber(d.duration) and tonumber(d.duration) > 0 then
				self.sess.duration = tonumber(d.duration)
			end
			if tonumber(d.pos) and tonumber(d.pos) > 0 and self.sess.pos < 3 then
				self.sess.pos = tonumber(d.pos)
			end
			self.sess.chapters = d.chapters_loop or {}
			if d.image and d.image ~= self.sess.imageUrl then
				self.sess.imageUrl = d.image
				self:_loadNpArtwork(d.image)
			end
		else
			self.sess.active   = false
			self.sess.source   = "music"
			self.sess.is_live  = false
			self.sess.chapters = {}
		end
		if self.npWindow then self.npWindow:reDraw() end
	end, true)
end

function _loadNpArtwork(self, imgUrl)
	local s = self:_server()
	if not s or not imgUrl then return end
	local path = imgUrl
	if not string.find(path, "^/") and not string.find(path, "^http") then
		path = "/" .. path
	end
	local holder = {}
	holder.setValue = function(_, surf)
		self.sess.artSurf = surf
		if self.npWindow then self.npWindow:reDraw() end
	end
	holder.getImage = function() return self.sess.artSurf end
	pcall(function() s:fetchArtwork(path, holder, "92x92") end)
end

function openNowPlaying(self)
	if self.npWindow and Framework:isWindowInStack(self.npWindow) then
		self.npWindow:hide(Window.transitionNone)
	end

	local w = Window("trm_np")
	w:setShowFrameworkWidgets(false)
	self.npWindow = w

	local bBack  = { x = 6,   y = 4, w = 74, h = 32 }
	local bSleep = { x = 418, y = 4, w = 56, h = 32 }
	local bUndo  = { x = 114, y = 112, w = 220, h = 24 }
	local bBar   = { x = 12,  y = 142, w = 456, h = 44 }

	local canvas = Canvas("np_canvas", function(screen)
		local ok, err = pcall(self._renderNowPlaying, self, screen, bBack, bSleep, bUndo, bBar)
		if not ok then log:error("TrmApp renderNP: ", tostring(err)) end
	end)
	w:addWidget(canvas)

	local tick = Timer(1000, function()
		if self.sess.mode == "play" and not self.sess.is_live then
			if self.sess.duration > 0 then
				self.sess.pos = math.min(self.sess.duration, (self.sess.pos or 0) + 1)
			else
				self.sess.pos = (self.sess.pos or 0) + 1
			end
			w:reDraw()
		end
	end)
	local syncPoll = Timer(5000, function() self:_refreshNowPlayingData() end)

	w:addListener(EVENT_WINDOW_ACTIVE, function()
		self:_refreshNowPlayingData()
		tick:start()
		syncPoll:start()
		return EVENT_UNUSED
	end)
	w:addListener(EVENT_WINDOW_INACTIVE, function()
		tick:stop()
		syncPoll:stop()
		return EVENT_UNUSED
	end)

	w:addListener(EVENT_MOUSE_PRESS, function(event)
		local x, y = event:getMouse()
		self:_onNowPlayingTap(x, y, bBack, bSleep, bUndo, bBar)
		return EVENT_CONSUME
	end)

	self:tieAndShowWindow(w)
	self:_refreshNowPlayingData()
	return w
end

function _npButtons(self)
	local s = self.sess
	local y, h = 220, 44
	local isLong = (s.source == "storytel" or s.source == "pocket" or s.source == "nrk_prog")
	if s.is_live then
		return {
			{ id = "live_start", label = _T(self, "TRMAPP_BTN_FROM_START"), col = C_NAVY,  x = 12,  y = y, w = 122, h = h },
			{ id = "live_back",  label = "-30s",      col = C_BTN,   x = 140, y = y, w = 78,  h = h },
			{ id = "play_pause", label = (s.mode == "play" and _T(self, "TRMAPP_BTN_PAUSE") or _T(self, "TRMAPP_BTN_PLAY")), col = C_GREEN, x = 224, y = y, w = 116, h = h },
			{ id = "live_now",   label = _T(self, "TRMAPP_BTN_LIVE"),   col = (s.lag > 0 and C_RED or C_BTN), x = 346, y = y, w = 122, h = h },
		}
	elseif isLong then
		local hasCh = type(s.chapters) == "table" and #s.chapters > 0
		local lastBtn = hasCh
			and { id = "chapters", label = (s.source == "nrk_prog" and _T(self, "TRMAPP_BTN_SEGMENTS") or _T(self, "TRMAPP_BTN_CHAPTERS")), col = C_BTN, x = 378, y = y, w = 90, h = h }
			or (s.source == "pocket"
				and { id = "pc_done", label = _T(self, "TRMAPP_BTN_DONE"), col = C_BTN, x = 378, y = y, w = 90, h = h }
				or  { id = "stop",    label = _T(self, "TRMAPP_BTN_STOP"),  col = C_RED, x = 378, y = y, w = 90, h = h })
		return {
			{ id = "skip_m15",   label = "-15s",  col = C_BTN,   x = 12,  y = y, w = 78, h = h },
			{ id = "play_pause", label = (s.mode == "play" and _T(self, "TRMAPP_BTN_PAUSE") or _T(self, "TRMAPP_BTN_PLAY")), col = C_GREEN, x = 96, y = y, w = 98, h = h },
			{ id = "skip_p30",   label = "+30s",  col = C_BTN,   x = 200, y = y, w = 78, h = h },
			{ id = "open_seek",  label = _T(self, "TRMAPP_BTN_SEEK"),  col = C_NAVY,  x = 284, y = y, w = 88, h = h },
			lastBtn,
		}
	else
		return {
			{ id = "vol_m",      label = "Vol -", col = C_BTN,   x = 12,  y = y, w = 96,  h = h },
			{ id = "play_pause", label = (s.mode == "play" and _T(self, "TRMAPP_BTN_PAUSE") or _T(self, "TRMAPP_BTN_PLAY")), col = C_GREEN, x = 116, y = y, w = 136, h = h },
			{ id = "stop",       label = _T(self, "TRMAPP_BTN_STOP"), col = C_RED,   x = 260, y = y, w = 104, h = h },
			{ id = "vol_p",      label = "Vol +", col = C_BTN,   x = 372, y = y, w = 96,  h = h },
		}
	end
end

function _renderNowPlaying(self, screen, bBack, bSleep, bUndo, bBar)
	local s = self.sess
	screen:filledRectangle(0, 0, 480, 272, C_BG)

	-- Topplinje
	_box(screen, 0, 0, 480, 40, C_TOP, C_LINE)
	_box(screen, bBack.x, bBack.y, bBack.w, bBack.h, C_BTN, C_LINE)
	_drawTxt(screen, self.f13, C_WHITE, _T(self, "TRMAPP_BTN_BACK"), bBack.x, bBack.y + 8, bBack.w, "center")

	local topTitle = s.badge or _T(self, "TRMAPP_NOW_PLAYING")
	if self.sleepMin and self.sleepMin > 0 then
		topTitle = topTitle .. "  (" .. _T(self, "TRMAPP_SLEEP_BADGE", self.sleepMin) .. ")"
	end
	_drawTxt(screen, self.f14, C_WHITE, topTitle, 86, 11, 326, "center")

	_box(screen, bSleep.x, bSleep.y, bSleep.w, bSleep.h, C_BTN, C_LINE)
	_drawTxt(screen, self.f12, C_SKY, _T(self, "TRMAPP_BTN_SLEEP"), bSleep.x, bSleep.y + 9, bSleep.w, "center")

	-- Omslag (92x92) + tittel og kapittel
	_box(screen, 12, 48, 92, 92, C_CARD, C_LINE)
	if s.artSurf then
		local iw, ih = s.artSurf:getSize()
		local sc = math.min(90 / iw, 90 / ih)
		local z = s.artSurf:zoom(sc, sc, 1)
		local zw, zh = z:getSize()
		z:blit(screen, 12 + math.floor((92 - zw) / 2), 48 + math.floor((92 - zh) / 2))
		z:release()
	else
		local tag = s.source == "storytel" and _T(self, "TRMAPP_TAG_BOOK") or (s.source == "pocket" and "POD" or _T(self, "TRMAPP_TAG_AUDIO"))
		_drawTxt(screen, self.f18, C_SKY, tag, 12, 82, 92, "center")
	end

	_drawTxt(screen, self.f16, C_WHITE, s.title or "", 114, 50, 354, "left")

	local ch = _findCurrentChapter(s.chapters, s.pos or 0)
	local subLine = s.subtitle or ""
	if ch and ch.title then
		subLine = (subLine ~= "" and (subLine .. " · ") or "") .. ch.title
	end
	_drawTxt(screen, self.f13, C_SKY, subLine, 114, 74, 354, "left")

	local infoLine = s.is_live
		and (s.lag > 0 and _T(self, "TRMAPP_LIVE_TIMESHIFT_LAG", _fmtHMS(s.lag)) or _T(self, "TRMAPP_LIVE_TIMESHIFT_READY"))
		or _T(self, "TRMAPP_CLOUD_SYNC_VOL", tostring(s.volume or 50))
	_drawTxt(screen, self.r12, C_DIM, infoLine, 114, 95, 354, "left")

	if self.undoPos ~= nil and not s.is_live then
		_box(screen, bUndo.x, bUndo.y, bUndo.w, bUndo.h, 0x422006FF, C_AMBER)
		_drawTxt(screen, self.f11, 0xFDE047FF, _T(self, "TRMAPP_UNDO_JUMP", _fmtHMS(self.undoPos)), bUndo.x, bUndo.y + 5, bUndo.w, "center")
	end

	-- Fremdriftsboks (trykk = åpner 2-trinns presisjonssøker!)
	_box(screen, bBar.x, bBar.y, bBar.w, bBar.h, C_CARD, C_LINE)
	if s.is_live then
		_drawTxt(screen, self.f12, C_LIGHT, s.lag > 0 and ("-" .. _fmtHMS(s.lag)) or _T(self, "TRMAPP_LIVE_UPPER"), bBar.x + 10, bBar.y + 6, 120, "left")
		_drawTxt(screen, self.f11, C_SKY, _T(self, "TRMAPP_LIVE_FROM_START_HINT"), bBar.x + 110, bBar.y + 7, 338, "right")
		_box(screen, bBar.x + 10, bBar.y + 26, bBar.w - 20, 10, C_BTN, nil)
		local liveW = s.lag > 0 and math.max(20, (bBar.w - 20) - math.floor(math.min(1, s.lag / 10800) * (bBar.w - 20))) or (bBar.w - 20)
		_box(screen, bBar.x + 10, bBar.y + 26, liveW, 10, C_BLUE, nil)
	else
		_drawTxt(screen, self.f12, C_WHITE, _fmtHMS(s.pos), bBar.x + 10, bBar.y + 5, 90, "left")
		_drawTxt(screen, self.f11, C_SKY, (s.duration > 300) and _T(self, "TRMAPP_TAP_PRECISION_SEEK") or "", bBar.x + 95, bBar.y + 6, 266, "center")
		_drawTxt(screen, self.f12, C_DIM, _fmtHMS(s.duration), bBar.x + bBar.w - 100, bBar.y + 5, 90, "right")

		local tw = bBar.w - 20
		_box(screen, bBar.x + 10, bBar.y + 26, tw, 11, C_BTN, nil)
		if s.duration and s.duration > 0 then
			local fw = math.max(2, math.min(tw, math.floor((s.pos / s.duration) * tw)))
			_box(screen, bBar.x + 10, bBar.y + 26, fw, 11, C_LIME, nil)
			if type(s.chapters) == "table" then
				for idx, c in ipairs(s.chapters) do
					if idx > 1 and tonumber(c.start) then
						local cx = bBar.x + 10 + math.floor((tonumber(c.start) / s.duration) * tw)
						if cx > bBar.x + 12 and cx < bBar.x + 10 + tw - 2 then
							screen:filledRectangle(cx, bBar.y + 26, cx, bBar.y + 36, 0xFFFFFF66)
						end
					end
				end
			end
		end
	end

	-- Nederste knapperad
	for _, b in ipairs(self:_npButtons()) do
		_box(screen, b.x, b.y, b.w, b.h, b.col, C_LINE)
		_drawTxt(screen, self.f14, C_WHITE, b.label, b.x, b.y + 13, b.w, "center")
	end
end

function _onNowPlayingTap(self, x, y, bBack, bSleep, bUndo, bBar)
	local p = self:_player()
	local s = self.sess

	if _inside(bBack, x, y) then
		if self.npWindow then self.npWindow:hide() end
		return
	end
	if _inside(bSleep, x, y) then
		self:openSleepMenu()
		return
	end
	if self.undoPos ~= nil and not s.is_live and _inside(bUndo, x, y) then
		local target = self.undoPos
		self.undoPos = nil
		s.pos = target
		self:_rpc({ "trm", "seek", "pos:" .. tostring(target) }, function() self:_refreshNowPlayingData() end, true)
		self:_toast(_T(self, "TRMAPP_TOAST_BACK_TO", _fmtHMS(target)))
		if self.npWindow then self.npWindow:reDraw() end
		return
	end
	if not s.is_live and s.duration and s.duration > 60 and _inside(bBar, x, y) then
		self:openPrecisionSeek()
		return
	end

	for _, b in ipairs(self:_npButtons()) do
		if _inside(b, x, y) then
			if b.id == "play_pause" and p then
				-- Send det knappen viser. «pause» uten verdi veksler, og kan starte musikk som alt er stoppet
				p:send({ "pause", (s.mode == "play") and 1 or 0 })
				s.mode = (s.mode == "play") and "pause" or "play"
				if s.mode == "pause" then self:_rpc({ "trm", "sync_now" }, nil, true) end
				if self.npWindow then self.npWindow:reDraw() end
			elseif b.id == "stop" and p then
				self:_rpc({ "trm", "sync_now" }, nil, true)
				p:send({ "stop" })
				s.mode = "stop"
				if self.npWindow then self.npWindow:hide() end
			elseif b.id == "skip_m15" or b.id == "skip_p30" then
				local d = (b.id == "skip_m15") and -15 or 30
				local np = math.max(0, math.min(s.duration > 0 and s.duration or 999999, (s.pos or 0) + d))
				s.pos = np
				self:_rpc({ "trm", "seek", "pos:" .. tostring(np) }, nil, true)
				if self.npWindow then self.npWindow:reDraw() end
			elseif b.id == "open_seek" then
				self:openPrecisionSeek()
			elseif b.id == "chapters" then
				self:openChaptersList()
			elseif b.id == "pc_done" then
				self:_rpc({ "trm", "pc_done" }, function()
					self:_toast(_T(self, "TRMAPP_PC_MARKED_DONE"))
					if self.npWindow then self.npWindow:hide() end
				end, true)
			elseif b.id == "live_start" and s.channel ~= "" then
				self:_toast(_T(self, "TRMAPP_STARTING_FROM_START"))
				self:_rpc({ "trm", "nrk_play_live", "id:" .. s.channel, "from_start:1" }, function()
					self:_refreshNowPlayingData()
				end, true)
			elseif b.id == "live_back" and s.channel ~= "" then
				local nl = (s.lag or 0) + 30
				self:_rpc({ "trm", "nrk_play_live", "id:" .. s.channel, "offset_back:" .. tostring(nl) }, function()
					self:_refreshNowPlayingData()
				end, true)
			elseif b.id == "live_now" and s.channel ~= "" then
				self:_toast(_T(self, "TRMAPP_JUMPING_TO_LIVE"))
				self:_rpc({ "trm", "nrk_play_live", "id:" .. s.channel }, function()
					self:_refreshNowPlayingData()
				end, true)
			elseif (b.id == "vol_m" or b.id == "vol_p") and p then
				p:send({ "mixer", "volume", b.id == "vol_p" and "+5" or "-5" })
				self:_refreshNowPlayingData()
			end
			return
		end
	end
end

------------------------------------------------------------------------
-- 2. TRM 2-TRINNS PRESISJONSSØK (5–20 TIMER + SEKUND-NØYAKTIG FINZOOM!)
------------------------------------------------------------------------

function _seekTarget(self)
	local dur = math.max(1, tonumber(self.sess.duration) or 1)
	return math.max(0, math.min(dur, math.floor(self.seekCoarse + self.seekFine + 0.5)))
end

function openPrecisionSeek(self)
	local dur = tonumber(self.sess.duration) or 0
	if dur <= 0 then
		self:_toast(_T(self, "TRMAPP_DURATION_NOT_READY"))
		return
	end

	self.seekCoarse = tonumber(self.sess.pos) or 0
	self.seekFine   = 0
	self.seekDrag   = nil

	local w = Window("trm_seek")
	w:setShowFrameworkWidgets(false)
	self.seekWindow = w

	local bCancel = { x = 6,   y = 4,   w = 78,  h = 32 }
	local bCommit = { x = 378, y = 4,   w = 96,  h = 32 }
	local rCoarse = { x = 16,  y = 86,  w = 448, h = 34 }
	local rFine   = { x = 16,  y = 158, w = 448, h = 34 }

	local nudges = {
		{ d = -1800, l = "-30m" }, { d = -300, l = "-5m" }, { d = -60, l = "-1m" }, { d = -15, l = "-15s" },
		{ d = 15,    l = "+15s" }, { d = 60,   l = "+1m" }, { d = 300, l = "+5m" }, { d = 1800, l = "+30m" },
	}
	local bw = 54
	for i, n in ipairs(nudges) do
		n.x = 12 + (i - 1) * (bw + 3)
		n.y = 222
		n.w = bw
		n.h = 42
	end

	local function updateDrag(mx)
		local ratio = math.max(0, math.min(1, (mx - 16) / 448))
		if self.seekDrag == "coarse" then
			self.seekCoarse = math.floor(ratio * dur)
		elseif self.seekDrag == "fine" then
			self.seekFine = math.floor((ratio - 0.5) * 1200) -- -600s (-10m) til +600s (+10m)
		end
		w:reDraw()
	end

	local canvas = Canvas("seek_canvas", function(screen)
		local ok, err = pcall(function()
			local target = self:_seekTarget()
			local delta  = target - (tonumber(self.sess.pos) or 0)
			screen:filledRectangle(0, 0, 480, 272, C_BG)

			-- Topplinje
			_box(screen, 0, 0, 480, 40, C_NAVY, C_LINE)
			_box(screen, bCancel.x, bCancel.y, bCancel.w, bCancel.h, C_BTN, C_LINE)
			_drawTxt(screen, self.f13, C_WHITE, _T(self, "TRMAPP_BTN_CANCEL"), bCancel.x, bCancel.y + 8, bCancel.w, "center")

			local hUnit = _T(self, "TRMAPP_UNIT_HOUR")
			_drawTxt(screen, self.f16, C_WHITE, _fmtHMS(target) .. "  (" .. _fmtSigned(delta, hUnit) .. ")", 88, 10, 286, "center")

			_box(screen, bCommit.x, bCommit.y, bCommit.w, bCommit.h, C_GREEN, C_LIME)
			_drawTxt(screen, self.f13, C_WHITE, _T(self, "TRMAPP_BTN_JUMP_HERE"), bCommit.x, bCommit.y + 8, bCommit.w, "center")

			-- Kapittelnavn live mens du drar!
			local ch = _findCurrentChapter(self.sess.chapters, target)
			local chTxt = ch and ch.title or (self.sess.title or "")
			_drawTxt(screen, self.f12, C_SKY, chTxt, 16, 45, 320, "left")
			_drawTxt(screen, self.f12, C_DIM, _T(self, "TRMAPP_NOW_POS", _fmtHMS(self.sess.pos)), 340, 45, 124, "right")

			-- 1. GROVSØK HELE BOKA
			_drawTxt(screen, self.f11, C_LIGHT, _T(self, "TRMAPP_SEEK_COARSE_LABEL", _fmtHMS(dur)), 16, 68, 448, "left")
			_box(screen, rCoarse.x, rCoarse.y, rCoarse.w, rCoarse.h, C_CARD, C_LINE)
			local curX = rCoarse.x + math.floor(((tonumber(self.sess.pos) or 0) / dur) * rCoarse.w)
			screen:filledRectangle(curX, rCoarse.y + 2, curX + 1, rCoarse.y + rCoarse.h - 3, C_AMBER)

			if type(self.sess.chapters) == "table" then
				for idx, c in ipairs(self.sess.chapters) do
					if idx > 1 and tonumber(c.start) then
						local cx = rCoarse.x + math.floor((tonumber(c.start) / dur) * rCoarse.w)
						screen:filledRectangle(cx, rCoarse.y + 6, cx, rCoarse.y + rCoarse.h - 7, 0xFFFFFF44)
					end
				end
			end
			local cPct = math.max(0, math.min(1, self.seekCoarse / dur))
			local cThumbX = rCoarse.x + math.floor(cPct * rCoarse.w)
			_box(screen, rCoarse.x, rCoarse.y + 1, math.max(2, cThumbX - rCoarse.x), rCoarse.h - 2, 0x0284C766, nil)
			_box(screen, math.max(rCoarse.x, cThumbX - 9), rCoarse.y - 2, 18, rCoarse.h + 4, C_BLUE, C_WHITE)

			-- 2. FIN-ZOOM (±10 MINUTTER)
			_drawTxt(screen, self.f11, C_LIGHT, _T(self, "TRMAPP_SEEK_FINE_LABEL", _fmtSigned(self.seekFine, hUnit)), 16, 140, 448, "left")
			_box(screen, rFine.x, rFine.y, rFine.w, rFine.h, C_CARD, C_LINE)
			local midX = rFine.x + math.floor(rFine.w / 2)
			screen:filledRectangle(midX, rFine.y + 3, midX, rFine.y + rFine.h - 4, 0xFFFFFF66)
			local fPct = math.max(0, math.min(1, (self.seekFine + 600) / 1200))
			local fThumbX = rFine.x + math.floor(fPct * rFine.w)
			_box(screen, math.max(rFine.x, fThumbX - 10), rFine.y - 2, 20, rFine.h + 4, C_LIME, C_WHITE)

			-- 3. HURTIGSTEG
			for _, n in ipairs(nudges) do
				_box(screen, n.x, n.y, n.w, n.h, C_BTN, C_LINE)
				_drawTxt(screen, self.f12, C_WHITE, n.l, n.x, n.y + 13, n.w, "center")
			end
		end)
		if not ok then log:error("TrmApp renderSeek: ", tostring(err)) end
	end)
	w:addWidget(canvas)

	w:addListener(EVENT_MOUSE_DOWN, function(event)
		local x, y = event:getMouse()
		if y >= rCoarse.y - 8 and y <= rCoarse.y + rCoarse.h + 8 then
			self.seekDrag = "coarse"
			updateDrag(x)
			return EVENT_CONSUME
		elseif y >= rFine.y - 8 and y <= rFine.y + rFine.h + 8 then
			self.seekDrag = "fine"
			updateDrag(x)
			return EVENT_CONSUME
		end
		return EVENT_UNUSED
	end)

	w:addListener(EVENT_MOUSE_DRAG, function(event)
		if self.seekDrag then
			local x = event:getMouse()
			updateDrag(x)
			return EVENT_CONSUME
		end
		return EVENT_UNUSED
	end)

	w:addListener(EVENT_MOUSE_UP, function()
		self.seekDrag = nil
		return EVENT_UNUSED
	end)

	w:addListener(EVENT_MOUSE_PRESS, function(event)
		local x, y = event:getMouse()
		if _inside(bCancel, x, y) then
			w:hide()
			return EVENT_CONSUME
		elseif _inside(bCommit, x, y) then
			local target = self:_seekTarget()
			self.undoPos = tonumber(self.sess.pos) or 0
			self.sess.pos = target
			self:_rpc({ "trm", "seek", "pos:" .. tostring(target) }, function()
				self:_refreshNowPlayingData()
			end, true)
			w:hide()
			self:_toast(_T(self, "TRMAPP_TOAST_JUMPED_TO", _fmtHMS(target)))
			if self.npWindow then self.npWindow:reDraw() end
			return EVENT_CONSUME
		end
		for _, n in ipairs(nudges) do
			if _inside(n, x, y) then
				if math.abs(n.d) >= 300 then
					self.seekCoarse = math.max(0, math.min(dur, self.seekCoarse + n.d))
				else
					local nf = self.seekFine + n.d
					if nf > 600 or nf < -600 then
						self.seekCoarse = math.max(0, math.min(dur, self.seekCoarse + nf))
						self.seekFine = 0
					else
						self.seekFine = nf
					end
				end
				w:reDraw()
				return EVENT_CONSUME
			end
		end
		return EVENT_CONSUME
	end)

	self:tieAndShowWindow(w)
	return w
end

------------------------------------------------------------------------
-- 3. KAPITTELLISTE / NRK-INNSLAG & SOVETIMER
------------------------------------------------------------------------

function openChaptersList(self)
	local chs = self.sess.chapters or {}
	local title = (self.sess.source == "nrk_prog") and _T(self, "TRMAPP_SEGMENTS_TITLE") or _T(self, "TRMAPP_CHAPTERS_TITLE", #chs)
	local w = Window("play_list", title)
	local menu = SimpleMenu("menu")
	for idx, c in ipairs(chs) do
		local st = tonumber(c.start) or 0
		local nxt = chs[idx + 1] and tonumber(chs[idx + 1].start) or (tonumber(self.sess.duration) or 999999)
		local active = (self.sess.pos or 0) >= st and (self.sess.pos or 0) < nxt
		local prefix = active and (_T(self, "TRMAPP_NOW_PLAYING") .. " > ") or ""
		menu:addItem({
			text = prefix .. tostring(c.title or _T(self, "TRMAPP_CHAPTER_NUM", idx)) .. "\n" .. _T(self, "TRMAPP_START_TIME", _fmtHMS(st)),
			sound = "WINDOWSHOW",
			callback = function()
				self.undoPos = tonumber(self.sess.pos) or 0
				self.sess.pos = st
				self:_rpc({ "trm", "seek", "pos:" .. tostring(st) }, function()
					self:_refreshNowPlayingData()
				end, true)
				w:hide()
				if self.npWindow then self.npWindow:reDraw() end
				return EVENT_CONSUME
			end,
		})
	end
	w:addWidget(menu)
	self:tieAndShowWindow(w)
	return w
end

function openSleepMenu(self)
	local w = Window("text_list", _T(self, "TRMAPP_SLEEP_TITLE"))
	local menu = SimpleMenu("menu")
	for _, m in ipairs({ 0, 15, 30, 45, 60 }) do
		local txt = (m == 0) and _T(self, "TRMAPP_SLEEP_OFF") or _T(self, "TRMAPP_SLEEP_STOP_IN", m)
		if self.sleepMin == m and m > 0 then txt = txt .. " (" .. _T(self, "TRMAPP_ACTIVE") .. ")" end
		menu:addItem({
			text = txt,
			sound = "CLICK",
			callback = function()
				self.sleepMin = m
				local p = self:_player()
				if p then p:send({ "sleep", m * 60 }) end
				w:hide()
				self:_toast(m == 0 and _T(self, "TRMAPP_SLEEP_TOAST_OFF") or _T(self, "TRMAPP_SLEEP_TOAST_MIN", m))
				if self.npWindow then self.npWindow:reDraw() end
				return EVENT_CONSUME
			end,
		})
	end
	w:addWidget(menu)
	self:tieAndShowWindow(w)
	return w
end

------------------------------------------------------------------------
-- 4. STORYTEL-APPEN PÅ TOUCH
------------------------------------------------------------------------

-- TRM 2.3.2: Storytel åpner den samme menyen som Lyrion, Material og Orange Squeeze
-- (TRM Storytel-pluginens toppmeny med lister, sjangre, bokhylle og boksider).
-- Den gamle bokhylla under brukes bare hvis serveren ikke har den menyen.
function openStorytelApp(self, accOverride)
	local ok, err = pcall(function()
		appletManager:callService("browserActionRequest", nil, {
			text    = "Storytel",
			window  = { text = "Storytel" },
			actions = { go = { cmd = { "trmstorytel", "items" }, params = { menu = "trmstorytel" } } },
		}, function(step)
			-- Uten denne viser SlimBrowser (9.0.1) aldri vinduet
			log:warn("TrmApp: Storytel-meny lastet")
		end)
	end)
	if ok then return end
	log:warn("TrmApp: Storytel-menyen fra serveren feilet, viser bokhylla: ", tostring(err))
	return self:openStorytelShelf(accOverride)
end

function openStorytelShelf(self, accOverride)
	local w = Window("play_list", _T(self, "TRMAPP_ST_LOADING_TITLE"))
	local menu = SimpleMenu("menu")
	menu:addItem({ text = _T(self, "TRMAPP_ST_LOADING_MSG") .. "\n" .. _T(self, "TRMAPP_PLEASE_WAIT") })
	w:addWidget(menu)
	self:tieAndShowWindow(w)

	local cmd = { "trm", "st_books" }
	if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end

	self:_rpc(cmd, function(d, err)
		if err or not d then
			menu:setItems({ { text = _T(self, "TRMAPP_ST_FETCH_ERR") .. "\n" .. tostring(err or _T(self, "TRMAPP_ST_CHECK_ACCOUNT")) } })
			return
		end
		w:setTitle("Storytel · " .. tostring(d.account_label or _T(self, "TRMAPP_ST_BOOKSHELF")))
		local items = {}
		for _, b in ipairs(d.books_loop or {}) do
			local dur = tonumber(b.duration) or 0
			local pos = tonumber(b.pos) or 0
			local pct = dur > 0 and math.floor((pos / dur) * 100) or 0
			local sub = tostring(b.author or "")
			if pos > 30 then
				sub = sub .. " · " .. _T(self, "TRMAPP_RESUME") .. " " .. _fmtHMS(pos) .. " (" .. pct .. "%)"
			elseif dur > 0 then
				sub = sub .. " · " .. _T(self, "TRMAPP_DURATION") .. " " .. _fmtHMS(dur)
			end
			table.insert(items, {
				text = tostring(b.title or _T(self, "TRMAPP_AUDIOBOOK")) .. "\n" .. sub,
				sound = "WINDOWSHOW",
				callback = function()
					self:_toast(_T(self, "TRMAPP_STARTING", tostring(b.title)))
					local pcmd = { "trm", "st_play", "id:" .. tostring(b.id) }
					if accOverride and accOverride ~= "" then table.insert(pcmd, "acc:" .. accOverride) end
					self:_rpc(pcmd, function(res, perr)
						if perr then
							self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(perr)))
						else
							self.undoPos = nil
							self:openNowPlaying()
						end
					end, true)
					return EVENT_CONSUME
				end,
			})
		end
		if #items == 0 then
			table.insert(items, { text = _T(self, "TRMAPP_ST_EMPTY_TITLE") .. "\n" .. _T(self, "TRMAPP_ST_EMPTY_HINT") })
		end
		menu:setItems(items)
	end, true)
	return w
end

------------------------------------------------------------------------
-- 5. POCKET CASTS-APPEN PÅ TOUCH
------------------------------------------------------------------------

local PC_BATCH = 25

local function _pcLocalKidsMode()
	local ok, isBarn = pcall(function()
		if appletManager and appletManager:isAppletLoaded("TileFavorites") then
			local tf = appletManager:getAppletInstance("TileFavorites")
			if tf and tf.getSettings then
				local st = tf:getSettings()
				if st and tonumber(st["barn"]) == 1 then
					return true
				end
			end
		end
		return false
	end)
	return (ok and isBarn) and true or false
end

local function _pcCleanText(s, maxLen)
	s = tostring(s or "")
	s = string.gsub(s, "<[^>]+>", " ")
	s = string.gsub(s, "%s+", " ")
	s = string.gsub(s, "^%s+", "")
	s = string.gsub(s, "%s+$", "")
	if maxLen and #s > maxLen then
		s = string.sub(s, 1, maxLen)
		s = _chop(s) .. "..."
	end
	return s
end

local function _pcCleanShowNotes(s)
	s = tostring(s or "")
	s = string.gsub(s, "\r\n", "\n")
	s = string.gsub(s, "<[bB][rR]%s*/?>", "\n")
	s = string.gsub(s, "</[pP]>", "\n\n")
	s = string.gsub(s, "</[dD][iI][vV]>", "\n")
	s = string.gsub(s, "</[lL][iI]>", "\n")
	s = string.gsub(s, "<[lL][iI][^>]*>", "- ")
	s = string.gsub(s, "<[^>]+>", "")
	s = string.gsub(s, "&nbsp;", " ")
	s = string.gsub(s, "&amp;", "&")
	s = string.gsub(s, "&lt;", "<")
	s = string.gsub(s, "&gt;", ">")
	s = string.gsub(s, "&quot;", "\"")
	s = string.gsub(s, "&#39;", "'")
	s = string.gsub(s, "\n%s*\n%s*\n+", "\n\n")
	s = string.gsub(s, "^%s+", "")
	s = string.gsub(s, "%s+$", "")
	return s
end

local function _pcEpSubtitle(self, ep, baseInfo)
	local s = tostring(baseInfo or "")
	if tonumber(ep.archived) == 1 then
		local tag = _T(self, "TRMAPP_PC_ARCHIVED_TAG")
		s = (s ~= "") and (s .. " · " .. tag) or tag
	end
	if tonumber(ep.starred) == 1 then
		s = (s ~= "") and ("★ " .. s) or "★"
	end
	return s
end

local function _pcSortLabel(self, sortKey)
	if sortKey == "oldest" then return _T(self, "TRMAPP_PC_SORT_OLDEST") end
	if sortKey == "shortest" then return _T(self, "TRMAPP_PC_SORT_SHORTEST") end
	if sortKey == "longest" then return _T(self, "TRMAPP_PC_SORT_LONGEST") end
	if sortKey == "title" then return _T(self, "TRMAPP_PC_SORT_TITLE") end
	return _T(self, "TRMAPP_PC_SORT_NEWEST")
end

local function _pcLoadMoreLabel(self, loadedCount, total)
	if total and total > loadedCount then
		local nextFrom = loadedCount + 1
		local nextTo = math.min(loadedCount + PC_BATCH, total)
		return _T(self, "TRMAPP_PC_LOAD_MORE_RANGE", nextFrom, nextTo, total)
	end
	return _T(self, "TRMAPP_PC_LOAD_MORE")
end

function openPocketApp(self, accOverride)
	self._pcCanExplore = false
	self._pcCanDiscover = false
	self._pcCanDel2 = false
	self._pcLocked = _pcLocalKidsMode()

	local w = Window("text_list", "Pocket Casts")
	local baseItems = {
		{
			text = _T(self, "TRMAPP_PC_IN_PROGRESS_MENU"),
			sound = "WINDOWSHOW",
			callback = function() self:_openPocketTab("in_progress", _T(self, "TRMAPP_PC_IN_PROGRESS"), accOverride); return EVENT_CONSUME end,
		},
		{
			text = _T(self, "TRMAPP_PC_UP_NEXT_MENU"),
			sound = "WINDOWSHOW",
			callback = function() self:_openPocketTab("up_next", "Up Next", accOverride); return EVENT_CONSUME end,
		},
		{
			text = _T(self, "TRMAPP_PC_NEW_EPISODES"),
			sound = "WINDOWSHOW",
			callback = function() self:_openPocketTab("new_releases", _T(self, "TRMAPP_PC_NEW_EPISODES"), accOverride); return EVENT_CONSUME end,
		},
		{
			text = _T(self, "TRMAPP_PC_MY_PODCASTS_MENU"),
			sound = "WINDOWSHOW",
			callback = function() self:_openPocketTab("subs", _T(self, "TRMAPP_PC_MY_PODCASTS"), accOverride); return EVENT_CONSUME end,
		},
	}
	local menu = SimpleMenu("menu", baseItems)
	w:addWidget(menu)
	self:tieAndShowWindow(w)

	local alive = true
	w:addListener(EVENT_WINDOW_POP, function()
		alive = false
		return EVENT_UNUSED
	end)

	local canSearch = false
	local canDiscover = false
	local canDel2 = false
	local appPocket = 1
	local rightsLock = false
	local boardLock = false
	local boardOk = false
	local pocketAcc = ""
	local pending = 5

	local function finishGate()
		pending = pending - 1
		if pending > 0 or not alive then return end
		local localBarn = _pcLocalKidsMode()
		local locked = rightsLock or boardLock or localBarn
		local allowed = (appPocket ~= 0)
		local hasAcc = (accOverride and accOverride ~= "") or (pocketAcc ~= "")
		local canExplore = canSearch and allowed and hasAcc and (not locked)

		self._pcLocked = locked
		self._pcCanExplore = canExplore
		self._pcCanDiscover = canDiscover and canExplore
		self._pcCanDel2 = canDel2 and allowed and (hasAcc or not boardOk)

		if not allowed then
			menu:setItems({ { text = _T(self, "TRMAPP_PC_UNAVAILABLE") .. "\n" .. _T(self, "TRMAPP_PC_UNAVAILABLE_HINT") } })
		elseif boardOk and not hasAcc then
			menu:setItems({ { text = _T(self, "TRMAPP_PC_NO_ACCOUNT") .. "\n" .. _T(self, "TRMAPP_PC_NO_ACCOUNT_HINT") } })
		elseif canExplore then
			local items = {}
			for _, it in ipairs(baseItems) do table.insert(items, it) end
			table.insert(items, {
				text = _T(self, "TRMAPP_PC_EXPLORE_MENU"),
				sound = "WINDOWSHOW",
				callback = function() self:_openPocketExplore(accOverride); return EVENT_CONSUME end,
			})
			menu:setItems(items)
		end
	end

	self:_rpc({ "can", "trm", "pc_search", "?" }, function(d)
		canSearch = (d and tonumber(d._can) == 1) or false
		finishGate()
	end, false)

	self:_rpc({ "can", "trm", "pc_discover", "?" }, function(d)
		canDiscover = (d and tonumber(d._can) == 1) or false
		finishGate()
	end, false)

	self:_rpc({ "can", "trm", "pc_ep_state", "?" }, function(d)
		canDel2 = (d and tonumber(d._can) == 1) or false
		finishGate()
	end, false)

	self:_rpc({ "trm", "rights" }, function(d)
		if d then
			if d.app_pocketcasts ~= nil then appPocket = tonumber(d.app_pocketcasts) or 1 end
			if tonumber(d.lock_menu) == 1 then rightsLock = true end
		end
		finishGate()
	end, true)

	local p = self:_player()
	local pid = p and p:getId() or ""
	local boardCmd = { "trm", "board" }
	if pid ~= "" then table.insert(boardCmd, "mac:" .. pid) end
	self:_rpc(boardCmd, function(d, err)
		if not err and type(d) == "table" and d.pocket_acc ~= nil then
			boardOk = true
			pocketAcc = tostring(d.pocket_acc or "")
			if tonumber(d.lock_menu) == 1 then boardLock = true end
		end
		finishGate()
	end, true)

	return w
end

function _openPocketExplore(self, accOverride)
	local w = Window("text_list", _T(self, "TRMAPP_PC_EXPLORE_TITLE"))
	local items = {
		{
			text = _T(self, "TRMAPP_PC_SEARCH_MENU"),
			sound = "WINDOWSHOW",
			callback = function() self:_openPocketSearchInput(accOverride); return EVENT_CONSUME end,
		},
	}
	if self._pcCanDiscover then
		table.insert(items, {
			text = _T(self, "TRMAPP_PC_DISCOVER_MENU"),
			sound = "WINDOWSHOW",
			callback = function() self:_openPocketDiscover(accOverride); return EVENT_CONSUME end,
		})
	end
	local menu = SimpleMenu("menu", items)
	w:addWidget(menu)
	self:tieAndShowWindow(w)
	return w
end

function _openPocketSearchInput(self, accOverride)
	local w = Window("text_list", _T(self, "TRMAPP_PC_SEARCH_TITLE"))
	local v = Textinput.textValue("", 1, 60)
	local ti = Textinput("textinput", v, function(_, val)
		local q = tostring(val)
		if q ~= "" then
			w:hide()
			self:_openPocketSearchResults(q, accOverride)
		end
		return true
	end)
	local kb = Keyboard("keyboard", "qwerty", ti)
	local backspace = Keyboard.backspace()
	local group = Group("keyboard_textinput", { textinput = ti, backspace = backspace })
	w:addWidget(group)
	w:addWidget(kb)
	w:focusWidget(group)
	self:tieAndShowWindow(w)
end

function _openPocketSearchResults(self, q, accOverride)
	local rw = Window("play_list", _T(self, "TRMAPP_SEARCH_RESULTS", q))
	local menu = SimpleMenu("menu", { { text = _T(self, "TRMAPP_PC_SEARCHING") .. "\n" .. q } })
	rw:addWidget(menu)
	self:tieAndShowWindow(rw)

	local cmd = { "trm", "pc_search", "q:" .. tostring(q), "limit:" .. tostring(PC_BATCH) }
	if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end

	self:_rpc(cmd, function(d, err)
		if err or not d then
			menu:setItems({ { text = _T(self, "TRMAPP_SEARCH_FAILED") .. "\n" .. tostring(err or "") } })
			return
		end
		local pods = d.podcasts_loop or {}
		local eps = d.episodes_loop or {}
		local function rebuildSearch()
			local items = {}
			for _, p in ipairs(pods) do
				local sub = _T(self, "TRMAPP_PC_TAG_PODCAST")
				local author = tostring(p.author or "")
				if author ~= "" then sub = sub .. " · " .. author end
				if tonumber(p.subscribed) == 1 then sub = sub .. " · " .. _T(self, "TRMAPP_PC_SUBSCRIBED") end
				table.insert(items, {
					text = tostring(p.title or _T(self, "TRMAPP_PODCAST")) .. "\n" .. sub,
					sound = "WINDOWSHOW",
					callback = function()
						self:_openPocketPodcast(p.uuid, p.title, accOverride)
						return EVENT_CONSUME
					end,
				})
			end
			for _, ep in ipairs(eps) do
				local dur = tonumber(ep.duration) or 0
				local info = tostring(ep.podcast_title or "")
				if dur > 0 then
					info = (info ~= "" and (info .. " · ") or "") .. math.floor(dur / 60) .. " min"
				end
				table.insert(items, {
					text = tostring(ep.title or "Episode") .. "\n" .. _pcEpSubtitle(self, ep, info),
					sound = "WINDOWSHOW",
					callback = function()
						self:_playPocketEp(ep, accOverride)
						return EVENT_CONSUME
					end,
					cmCallback = function()
						self:_openPocketEpActions(ep, accOverride, { fromTab = "search", onChanged = rebuildSearch })
						return EVENT_CONSUME
					end,
				})
			end
			if #items == 0 then
				table.insert(items, { text = _T(self, "TRMAPP_SEARCH_NO_HITS", tostring(q)) .. "\n" .. _T(self, "TRMAPP_SEARCH_TRY_ANOTHER") })
			end
			menu:setItems(items)
		end
		rebuildSearch()
	end, true)
end

local PC_DISC = {
	head = {
		["featured"]              = "TRMAPP_PC_DISC_FEATURED",
		["trending"]              = "TRMAPP_PC_DISC_TRENDING",
		["popular"]               = "TRMAPP_PC_DISC_POPULAR",
		["staff picks"]           = "TRMAPP_PC_DISC_STAFF_PICKS",
		["you might like"]        = "TRMAPP_PC_DISC_MIGHT_LIKE",
		["loved by listeners of"] = "TRMAPP_PC_DISC_LOVED_BY",
		["because you like"]      = "TRMAPP_PC_DISC_BECAUSE",
		["browse by category"]    = "TRMAPP_PC_CATEGORIES_MENU",
		["categories"]            = "TRMAPP_PC_CATEGORIES_MENU",
		["networks"]              = "TRMAPP_PC_DISC_NETWORKS",
		["podcast networks"]      = "TRMAPP_PC_DISC_NETWORKS",
		["new & noteworthy"]      = "TRMAPP_PC_DISC_NEW_NOTE",
		["featured episodes"]     = "TRMAPP_PC_DISC_FEAT_EPS",
		["fresh episodes"]        = "TRMAPP_PC_DISC_FEAT_EPS",
	},
	cat = {
		["arts"]                    = "Kunst",
		["business"]                = "Næringsliv",
		["comedy"]                  = "Humor",
		["education"]               = "Utdanning",
		["leisure"]                 = "Fritid",
		["government"]              = "Myndigheter",
		["health & fitness"]        = "Helse og trening",
		["health"]                  = "Helse og trening",
		["kids & family"]           = "Barn og familie",
		["family"]                  = "Barn og familie",
		["music"]                   = "Musikk",
		["news"]                    = "Nyheter",
		["religion & spirituality"] = "Religion og livssyn",
		["spirituality"]            = "Religion og livssyn",
		["science"]                 = "Vitenskap",
		["society & culture"]       = "Samfunn og kultur",
		["culture"]                 = "Samfunn og kultur",
		["sports"]                  = "Sport",
		["technology"]              = "Teknologi",
		["tv & film"]               = "TV og film",
		["fiction"]                 = "Fiksjon",
		["history"]                 = "Historie",
		["true crime"]              = "Krim",
	},
	reg = {
		at = "Østerrike", au = "Australia", be = "Belgia", br = "Brasil",
		ca = "Canada", ch = "Sveits", cn = "Kina", cz = "Tsjekkia",
		de = "Tyskland", dk = "Danmark", es = "Spania", fi = "Finland",
		fr = "Frankrike", gb = "Storbritannia", global = "Hele verden", hk = "Hongkong",
		ie = "Irland", il = "Israel", ["in"] = "India", it = "Italia",
		jp = "Japan", kr = "Sør-Korea", mx = "Mexico", nl = "Nederland",
		no = "Norge", nz = "New Zealand", ph = "Filippinene", pl = "Polen",
		pt = "Portugal", ru = "Russland", sa = "Saudi-Arabia", se = "Sverige",
		sg = "Singapore", tr = "Tyrkia", tw = "Taiwan", ua = "Ukraina",
		us = "USA", za = "Sør-Afrika",
	},
	regName = {
		["austria"] = "Østerrike", ["australia"] = "Australia", ["belgium"] = "Belgia",
		["brazil"] = "Brasil", ["canada"] = "Canada", ["switzerland"] = "Sveits",
		["china"] = "Kina", ["czechia"] = "Tsjekkia", ["czech republic"] = "Tsjekkia",
		["germany"] = "Tyskland", ["denmark"] = "Danmark", ["spain"] = "Spania",
		["finland"] = "Finland", ["france"] = "Frankrike", ["united kingdom"] = "Storbritannia",
		["uk"] = "Storbritannia", ["worldwide"] = "Hele verden", ["hong kong"] = "Hongkong",
		["ireland"] = "Irland", ["israel"] = "Israel", ["india"] = "India",
		["italy"] = "Italia", ["japan"] = "Japan", ["south korea"] = "Sør-Korea",
		["mexico"] = "Mexico", ["netherlands"] = "Nederland", ["norway"] = "Norge",
		["new zealand"] = "New Zealand", ["philippines"] = "Filippinene", ["poland"] = "Polen",
		["portugal"] = "Portugal", ["russia"] = "Russland", ["saudi arabia"] = "Saudi-Arabia",
		["sweden"] = "Sverige", ["singapore"] = "Singapore", ["turkey"] = "Tyrkia",
		["türkiye"] = "Tyrkia", ["taiwan"] = "Taiwan", ["ukraine"] = "Ukraina",
		["united states"] = "USA", ["usa"] = "USA", ["south africa"] = "Sør-Afrika",
	},
}

function _pcLocalizeRegion(self, code, name)
	local raw = tostring(name or code or "")
	if _T(self, "TRMAPP_LANG_CODE") ~= "NO" then return raw end
	if code and code ~= "" then
		local byCode = PC_DISC.reg[string.lower(tostring(code))]
		if byCode then return byCode end
	end
	local ln = string.lower((tostring(name or "")):gsub("^%s+", ""):gsub("%s+$", ""))
	return PC_DISC.regName[ln] or PC_DISC.reg[ln] or raw
end

function _pcLocalizeCategory(self, name)
	local raw = tostring(name or "")
	if _T(self, "TRMAPP_LANG_CODE") ~= "NO" then return raw end
	local lc = string.lower(raw:gsub("^%s+", ""):gsub("%s+$", ""))
	return PC_DISC.cat[lc] or raw
end

function _pcLocalizeDiscoverTitle(self, title)
	local raw = tostring(title or "")
	if _T(self, "TRMAPP_LANG_CODE") ~= "NO" or raw == "" then return raw end
	local t = raw:gsub("^%s+", ""):gsub("%s+$", "")
	local lc = string.lower(t)
	local key = PC_DISC.head[lc]
	if key then return _T(self, key) end
	if PC_DISC.cat[lc] then return PC_DISC.cat[lc] end
	if lc:sub(1, 16) == "most popular in " then
		return _T(self, "TRMAPP_PC_DISC_MOST_POP_IN", self:_pcLocalizeCategory(t:sub(17)))
	end
	if lc:sub(1, 11) == "popular in " then
		return _T(self, "TRMAPP_PC_DISC_POPULAR_IN", self:_pcLocalizeRegion("", t:sub(12)))
	end
	local n, yr = lc:match("^top (%d+) of (%d%d%d%d)$")
	if n and yr then return _T(self, "TRMAPP_PC_DISC_TOP_OF", n, yr) end
	local topN = lc:match("^top (%d+)$")
	if topN then return _T(self, "TRMAPP_PC_DISC_TOP_N", topN) end
	local bestYr = lc:match("^best of (%d%d%d%d)$")
	if bestYr then return _T(self, "TRMAPP_PC_DISC_BEST_OF", bestYr) end
	if lc:sub(1, 22) == "loved by listeners of " then
		return _T(self, "TRMAPP_PC_DISC_LOVED_BY") .. " " .. t:sub(23)
	end
	if lc:sub(1, 17) == "because you like " then
		return _T(self, "TRMAPP_PC_DISC_BECAUSE") .. " " .. t:sub(18)
	end
	return raw
end

function _openPocketDiscover(self, accOverride)
	local w = Window("text_list", _T(self, "TRMAPP_PC_DISCOVER_TITLE"))
	local menu = SimpleMenu("menu", { { text = _T(self, "TRMAPP_PC_LOADING") .. "\n" .. _T(self, "TRMAPP_PLEASE_WAIT") } })
	w:addWidget(menu)
	self:tieAndShowWindow(w)

	local function loadDiscover(regionCode, saveRegion)
		menu:setItems({ { text = _T(self, "TRMAPP_PC_LOADING") .. "\n" .. _T(self, "TRMAPP_PLEASE_WAIT") } })
		local cmd = { "trm", "pc_discover", "lang:" .. _T(self, "TRMAPP_LANG_CODE") }
		if regionCode and regionCode ~= "" then table.insert(cmd, "region:" .. regionCode) end
		if saveRegion then table.insert(cmd, "save_region:1") end
		if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end

		self:_rpc(cmd, function(d, err)
			if err or not d then
				menu:setItems({ { text = _T(self, "TRMAPP_PC_ERR") .. "\n" .. tostring(err or "") } })
				return
			end
			local curRegion = tostring(d.region or "")
			local regionName = self:_pcLocalizeRegion(curRegion, d.region_name or curRegion)
			local items = {}
			for _, sec in ipairs(d.sections_loop or {}) do
				if sec.source_id and sec.source_id ~= "" then
					local secTitle = self:_pcLocalizeDiscoverTitle(sec.title or sec.id or "")
					table.insert(items, {
						text = secTitle,
						sound = "WINDOWSHOW",
						callback = function()
							self:_openPocketDiscoverList(sec.source_id, secTitle, accOverride, curRegion)
							return EVENT_CONSUME
						end,
					})
				end
			end
			local cats = d.categories_loop or {}
			if #cats > 0 then
				table.insert(items, {
					text = _T(self, "TRMAPP_PC_CATEGORIES_MENU"),
					sound = "WINDOWSHOW",
					callback = function()
						self:_openPocketDiscoverCategories(cats, accOverride, curRegion)
						return EVENT_CONSUME
					end,
				})
			end
			local regions = d.regions_loop or {}
			if #regions > 0 then
				table.insert(items, {
					text = _T(self, "TRMAPP_PC_COUNTRY_ROW", regionName),
					sound = "WINDOWSHOW",
					callback = function()
						self:_openPocketRegionPicker(regions, curRegion, function(newCode)
							loadDiscover(newCode, true)
						end)
						return EVENT_CONSUME
					end,
				})
			end
			if #items == 0 then
				table.insert(items, { text = _T(self, "TRMAPP_PC_EMPTY_TITLE") .. "\n" .. _T(self, "TRMAPP_PC_EMPTY_HINT") })
			end
			menu:setItems(items)
		end, true)
	end

	loadDiscover(nil, false)
	return w
end

function _openPocketDiscoverCategories(self, cats, accOverride, region)
	local w = Window("text_list", _T(self, "TRMAPP_PC_CATEGORIES_TITLE"))
	local items = {}
	for _, c in ipairs(cats or {}) do
		if c.source_id and c.source_id ~= "" then
			local catName = self:_pcLocalizeCategory(c.name or "")
			table.insert(items, {
				text = catName,
				sound = "WINDOWSHOW",
				callback = function()
					self:_openPocketDiscoverList(c.source_id, catName, accOverride, region)
					return EVENT_CONSUME
				end,
			})
		end
	end
	local menu = SimpleMenu("menu", items)
	w:addWidget(menu)
	self:tieAndShowWindow(w)
end

function _openPocketRegionPicker(self, regions, curRegion, onPick)
	local w = Window("text_list", _T(self, "TRMAPP_PC_COUNTRY_TITLE"))
	local items = {}
	for _, r in ipairs(regions or {}) do
		local code = tostring(r.code or "")
		local name = self:_pcLocalizeRegion(code, r.name or code)
		local prefix = (code == curRegion) and "* " or ""
		table.insert(items, {
			text = prefix .. name,
			sound = "WINDOWSHOW",
			callback = function()
				w:hide()
				if onPick then onPick(code) end
				return EVENT_CONSUME
			end,
		})
	end
	local menu = SimpleMenu("menu", items)
	w:addWidget(menu)
	self:tieAndShowWindow(w)
end

function _openPocketDiscoverList(self, sourceId, title, accOverride, region)
	local w = Window("play_list", self:_pcLocalizeDiscoverTitle(title or _T(self, "TRMAPP_PC_DISCOVER_TITLE")))
	local menu = SimpleMenu("menu", { { text = _T(self, "TRMAPP_PC_LOADING") .. "\n" .. _T(self, "TRMAPP_PLEASE_WAIT") } })
	w:addWidget(menu)
	self:tieAndShowWindow(w)

	local loaded = {}
	local total = 0
	local hasMore = false
	local loading = false

	local loadPage

	local function rebuildMenu()
		local items = {}
		for _, it in ipairs(loaded) do
			if it.item_type == "episode" then
				local dur = tonumber(it.duration) or 0
				local info = tostring(it.podcast_title or "")
				if dur > 0 then
					info = (info ~= "" and (info .. " · ") or "") .. math.floor(dur / 60) .. " min"
				end
				table.insert(items, {
					text = tostring(it.title or "Episode") .. "\n" .. _pcEpSubtitle(self, it, info),
					sound = "WINDOWSHOW",
					callback = function()
						self:_playPocketEp(it, accOverride)
						return EVENT_CONSUME
					end,
					cmCallback = function()
						self:_openPocketEpActions(it, accOverride, { fromTab = "discover", onChanged = rebuildMenu })
						return EVENT_CONSUME
					end,
				})
			else
				local sub = tostring(it.author or "")
				if tonumber(it.subscribed) == 1 then
					sub = (sub ~= "" and (sub .. " · ") or "") .. _T(self, "TRMAPP_PC_SUBSCRIBED")
				end
				table.insert(items, {
					text = tostring(it.title or _T(self, "TRMAPP_PODCAST")) .. "\n" .. sub,
					sound = "WINDOWSHOW",
					callback = function()
						self:_openPocketPodcast(it.uuid, it.title, accOverride)
						return EVENT_CONSUME
					end,
				})
			end
		end
		if #items == 0 then
			table.insert(items, { text = _T(self, "TRMAPP_PC_EMPTY_TITLE") .. "\n" .. _T(self, "TRMAPP_PC_EMPTY_HINT") })
		elseif hasMore then
			table.insert(items, {
				text = _pcLoadMoreLabel(self, #loaded, total),
				sound = "WINDOWSHOW",
				callback = function()
					if not loading then loadPage(#loaded) end
					return EVENT_CONSUME
				end,
			})
		end
		menu:setItems(items)
	end

	loadPage = function(offset)
		loading = true
		local cmd = {
			"trm", "pc_discover_list",
			"source_id:" .. tostring(sourceId),
			"offset:" .. tostring(offset),
			"limit:" .. tostring(PC_BATCH),
			"lang:" .. _T(self, "TRMAPP_LANG_CODE"),
		}
		if region and region ~= "" then table.insert(cmd, "region:" .. region) end
		if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end

		self:_rpc(cmd, function(d, err)
			loading = false
			if err or not d then
				if offset == 0 then
					menu:setItems({ { text = _T(self, "TRMAPP_PC_ERR") .. "\n" .. tostring(err or "") } })
				else
					self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(err or "")))
				end
				return
			end
			if offset == 0 and d.title and d.title ~= "" then
				w:setTitle(self:_pcLocalizeDiscoverTitle(d.title))
			end
			for _, it in ipairs(d.items_loop or {}) do
				table.insert(loaded, it)
			end
			total = tonumber(d.total) or #loaded
			hasMore = (tonumber(d.has_more) == 1)
			rebuildMenu()
		end, true)
	end

	loadPage(0)
end

function _openPocketTab(self, tab, title, accOverride)
	local w = Window("play_list", "Pocket Casts · " .. title)
	local menu = SimpleMenu("menu", { { text = _T(self, "TRMAPP_PC_LOADING") .. "\n" .. _T(self, "TRMAPP_PLEASE_WAIT") } })
	w:addWidget(menu)
	self:tieAndShowWindow(w)

	local loaded = {}
	local total = 0
	local hasMore = false
	local loading = false

	local loadPage

	local function reloadTab()
		loaded = {}
		total = 0
		hasMore = false
		menu:setItems({ { text = _T(self, "TRMAPP_PC_LOADING") .. "\n" .. _T(self, "TRMAPP_PLEASE_WAIT") } })
		loadPage(0)
	end

	local function rebuildMenu()
		local items = {}
		if tab == "subs" then
			for _, p in ipairs(loaded) do
				table.insert(items, {
					text = tostring(p.title or _T(self, "TRMAPP_PODCAST")) .. "\n" .. tostring(p.author or ""),
					sound = "WINDOWSHOW",
					callback = function()
						self:_openPocketPodcast(p.uuid, p.title, accOverride)
						return EVENT_CONSUME
					end,
				})
			end
		else
			for _, ep in ipairs(loaded) do
				local pos = tonumber(ep.pos) or 0
				local dur = tonumber(ep.duration) or 0
				local info = tostring(ep.podcast_title or "")
				if pos > 15 then
					info = info .. " · " .. _T(self, "TRMAPP_RESUME") .. " " .. _fmtHMS(pos)
				elseif dur > 0 then
					info = info .. " · " .. math.floor(dur / 60) .. " min"
				end
				table.insert(items, {
					text = tostring(ep.title or "Episode") .. "\n" .. _pcEpSubtitle(self, ep, info),
					sound = "WINDOWSHOW",
					callback = function()
						self:_playPocketEp(ep, accOverride)
						return EVENT_CONSUME
					end,
					cmCallback = function()
						self:_openPocketEpActions(ep, accOverride, { fromTab = tab, onChanged = reloadTab })
						return EVENT_CONSUME
					end,
				})
			end
		end
		if #items == 0 then
			table.insert(items, { text = _T(self, "TRMAPP_PC_EMPTY_TITLE") .. "\n" .. _T(self, "TRMAPP_PC_EMPTY_HINT") })
		else
			if hasMore then
				table.insert(items, {
					text = _pcLoadMoreLabel(self, #loaded, total),
					sound = "WINDOWSHOW",
					callback = function()
						if not loading then loadPage(#loaded) end
						return EVENT_CONSUME
					end,
				})
			end
			if tab == "up_next" and self._pcCanDel2 and (not self._pcLocked) then
				table.insert(items, {
					text = _T(self, "TRMAPP_PC_CLEAR_QUEUE_ROW"),
					sound = "WINDOWSHOW",
					callback = function()
						self:_confirmPocketClearUpNext(accOverride, reloadTab)
						return EVENT_CONSUME
					end,
				})
			end
		end
		menu:setItems(items)
	end

	loadPage = function(offset)
		loading = true
		local cmd = {
			"trm", "pc_list",
			"tab:" .. tab,
			"offset:" .. tostring(offset),
			"limit:" .. tostring(PC_BATCH),
		}
		if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end

		self:_rpc(cmd, function(d, err)
			loading = false
			if err or not d then
				if offset == 0 then
					menu:setItems({ { text = _T(self, "TRMAPP_PC_ERR") .. "\n" .. tostring(err or "") } })
				else
					self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(err or "")))
				end
				return
			end
			for _, it in ipairs(d.items_loop or {}) do
				table.insert(loaded, it)
			end
			total = tonumber(d.total) or #loaded
			hasMore = (tonumber(d.has_more) == 1)
			rebuildMenu()
		end, true)
	end

	loadPage(0)
end

function _openPocketPodcast(self, uuid, title, accOverride, opts)
	local w = Window("play_list", tostring(title or _T(self, "TRMAPP_PODCAST")))
	local menu = SimpleMenu("menu", { { text = _T(self, "TRMAPP_LOADING_EPISODES") .. "\n" .. tostring(title or "") } })
	w:addWidget(menu)
	self:tieAndShowWindow(w)

	local curSort = (opts and opts.sort) or "newest"
	local curQ = (opts and opts.q) or ""
	local curArchived = (opts and opts.include_archived) and true or false
	local loadedEps = {}
	local podInfo = {
		uuid = tostring(uuid or ""),
		title = tostring(title or _T(self, "TRMAPP_PODCAST")),
		author = "",
		description = "",
		subscribed = false,
	}
	local hasMeta = false
	local totalEps = 0
	local hasMore = false
	local loading = false
	local reqSeq = 0

	local loadPage

	local function reloadPod()
		loadedEps = {}
		totalEps = 0
		hasMore = false
		menu:setItems({ { text = _T(self, "TRMAPP_LOADING_EPISODES") .. "\n" .. podInfo.title } })
		loadPage(0)
	end

	local function rebuildMenu()
		local items = {}
		if hasMeta and (not self._pcLocked) and (self._pcCanExplore or self._pcCanDel2) then
			if self._pcCanExplore then
				local subStatus = podInfo.subscribed and _T(self, "TRMAPP_PC_SUBSCRIBED") or _T(self, "TRMAPP_PC_FOLLOW")
				if podInfo.author ~= "" then
					subStatus = subStatus .. " · " .. podInfo.author
				end
				table.insert(items, {
					text = _T(self, "TRMAPP_PC_ABOUT_FOLLOW") .. "\n" .. subStatus,
					sound = "WINDOWSHOW",
					callback = function()
						self:_openPocketPodcastInfo(podInfo, accOverride, function(newSub)
							podInfo.subscribed = newSub
							rebuildMenu()
						end)
						return EVENT_CONSUME
					end,
				})
			end
			local sortSub = _pcSortLabel(self, curSort)
			if curQ ~= "" then sortSub = sortSub .. " · " .. curQ end
			if curArchived then sortSub = sortSub .. " · " .. _T(self, "TRMAPP_PC_ARCHIVED_SHORT") end
			table.insert(items, {
				text = _T(self, "TRMAPP_PC_SORT_SEARCH") .. "\n" .. sortSub,
				sound = "WINDOWSHOW",
				callback = function()
					self:_openPocketSortSearchMenu(curSort, curQ, curArchived, function(newSort, newQ, newArchived)
						curSort = newSort
						curQ = newQ
						curArchived = newArchived and true or false
						reloadPod()
					end)
					return EVENT_CONSUME
				end,
			})
		end

		for _, ep in ipairs(loadedEps) do
			local pos = tonumber(ep.pos) or 0
			local dur = tonumber(ep.duration) or 0
			local sub = pos > 15 and _T(self, "TRMAPP_RESUME_OF", _fmtHMS(pos), _fmtHMS(dur)) or (_T(self, "TRMAPP_DURATION") .. " " .. _fmtHMS(dur))
			table.insert(items, {
				text = tostring(ep.title or "Episode") .. "\n" .. _pcEpSubtitle(self, ep, sub),
				sound = "WINDOWSHOW",
				callback = function()
					self:_playPocketEp(ep, accOverride)
					return EVENT_CONSUME
				end,
				cmCallback = function()
					self:_openPocketEpActions(ep, accOverride, {
						podUuid = podInfo.uuid,
						podInfo = hasMeta and podInfo or nil,
						onSubChanged = function(newSub)
							podInfo.subscribed = newSub
							rebuildMenu()
						end,
						onChanged = reloadPod,
					})
					return EVENT_CONSUME
				end,
			})
		end

		if #loadedEps == 0 then
			if curQ ~= "" then
				table.insert(items, { text = _T(self, "TRMAPP_SEARCH_NO_HITS", curQ) .. "\n" .. _T(self, "TRMAPP_SEARCH_TRY_ANOTHER") })
			else
				table.insert(items, { text = _T(self, "TRMAPP_PC_EMPTY_TITLE") .. "\n" .. _T(self, "TRMAPP_PC_EMPTY_HINT") })
			end
		elseif hasMore then
			table.insert(items, {
				text = _pcLoadMoreLabel(self, #loadedEps, totalEps),
				sound = "WINDOWSHOW",
				callback = function()
					if not loading then loadPage(#loadedEps) end
					return EVENT_CONSUME
				end,
			})
		end
		menu:setItems(items)
	end

	loadPage = function(offset)
		loading = true
		reqSeq = reqSeq + 1
		local mySeq = reqSeq
		local cmd = {
			"trm", "pc_pod",
			"uuid:" .. tostring(uuid),
			"offset:" .. tostring(offset),
			"limit:" .. tostring(PC_BATCH),
			"sort:" .. tostring(curSort),
		}
		if curQ ~= "" then table.insert(cmd, "q:" .. curQ) end
		if curArchived then table.insert(cmd, "include_archived:1") end
		if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end

		self:_rpc(cmd, function(d, err)
			if mySeq ~= reqSeq then return end
			loading = false
			if err or not d then
				if offset == 0 then
					menu:setItems({ { text = _T(self, "TRMAPP_ERR_EPISODES") .. "\n" .. tostring(err or "") } })
				else
					self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(err or "")))
				end
				return
			end
			if offset == 0 then
				hasMeta = (d.total_episodes ~= nil)
				if d.title and d.title ~= "" then
					podInfo.title = tostring(d.title)
					w:setTitle(podInfo.title)
				end
				podInfo.author = tostring(d.author or "")
				podInfo.description = tostring(d.description or "")
				podInfo.subscribed = (tonumber(d.subscribed) == 1)
				totalEps = tonumber(d.total_episodes) or 0
			end
			for _, ep in ipairs(d.episodes_loop or {}) do
				if not ep.podcast_uuid or ep.podcast_uuid == "" then ep.podcast_uuid = podInfo.uuid end
				if not ep.podcast_title or ep.podcast_title == "" then ep.podcast_title = podInfo.title end
				table.insert(loadedEps, ep)
			end
			hasMore = (tonumber(d.has_more) == 1)
			rebuildMenu()
		end, true)
	end

	loadPage(0)
end

function _openPocketPodcastInfo(self, podInfo, accOverride, onSubChanged)
	local w = Window("text_list", tostring(podInfo.title or _T(self, "TRMAPP_PODCAST")))
	local desc = _pcCleanText(podInfo.description, 280)
	local header = ""
	if podInfo.author and podInfo.author ~= "" then
		header = podInfo.author .. "\n"
	end
	if desc ~= "" then
		header = header .. desc
	else
		header = header .. _T(self, "TRMAPP_PC_NO_DESC")
	end

	local menu = SimpleMenu("menu", {})
	menu:setHeaderWidget(Textarea("help_text", header))

	local function rebuildInfoMenu()
		local items = {}
		if self._pcCanExplore and (not self._pcLocked) then
			if podInfo.subscribed then
				table.insert(items, {
					text = _T(self, "TRMAPP_PC_UNSUBSCRIBE"),
					sound = "WINDOWSHOW",
					callback = function()
						self:_confirmPocketUnsubscribe(podInfo, accOverride, function()
							podInfo.subscribed = false
							if onSubChanged then onSubChanged(false) end
							rebuildInfoMenu()
						end)
						return EVENT_CONSUME
					end,
				})
			else
				table.insert(items, {
					text = _T(self, "TRMAPP_PC_SUBSCRIBE"),
					sound = "WINDOWSHOW",
					callback = function()
						local cmd = { "trm", "pc_subscribe", "uuid:" .. tostring(podInfo.uuid) }
						if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end
						self:_rpc(cmd, function(d, err)
							if err or not d or tonumber(d.ok) ~= 1 then
								self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(err or "")))
								return
							end
							podInfo.subscribed = true
							self:_toast(_T(self, "TRMAPP_PC_SUBSCRIBED_TOAST"))
							if onSubChanged then onSubChanged(true) end
							rebuildInfoMenu()
						end, true)
						return EVENT_CONSUME
					end,
				})
			end
		end
		menu:setItems(items)
	end

	rebuildInfoMenu()
	w:addWidget(menu)
	self:tieAndShowWindow(w)
end

function _confirmPocketUnsubscribe(self, podInfo, accOverride, onDone)
	local w = Window("text_list", _T(self, "TRMAPP_PC_UNSUB_CONFIRM_TITLE"))
	local menu = SimpleMenu("menu", {
		{
			text = _T(self, "TRMAPP_PC_UNSUBSCRIBE"),
			sound = "WINDOWSHOW",
			callback = function()
				local cmd = { "trm", "pc_unsubscribe", "uuid:" .. tostring(podInfo.uuid) }
				if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end
				self:_rpc(cmd, function(d, err)
					w:hide()
					if err or not d or tonumber(d.ok) ~= 1 then
						self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(err or "")))
						return
					end
					self:_toast(_T(self, "TRMAPP_PC_UNSUBSCRIBED_TOAST"))
					if onDone then onDone() end
				end, true)
				return EVENT_CONSUME
			end,
		},
		{
			text = _T(self, "TRMAPP_BTN_CANCEL"),
			sound = "WINDOWHIDE",
			callback = function()
				w:hide()
				return EVENT_CONSUME
			end,
		},
	})
	menu:setHeaderWidget(Textarea("help_text", _T(self, "TRMAPP_PC_UNSUB_CONFIRM_MSG", tostring(podInfo.title or _T(self, "TRMAPP_PODCAST")))))
	w:addWidget(menu)
	self:tieAndShowWindow(w)
end

function _openPocketSortSearchMenu(self, curSort, curQ, curArchived, onApply)
	local w = Window("text_list", _T(self, "TRMAPP_PC_SORT_SEARCH"))
	local items = {
		{
			text = _T(self, "TRMAPP_PC_SEARCH_IN_POD"),
			sound = "WINDOWSHOW",
			callback = function()
				w:hide()
				local kw = Window("text_list", _T(self, "TRMAPP_PC_SEARCH_IN_POD"))
				local v = Textinput.textValue(curQ or "", 0, 60)
				local ti = Textinput("textinput", v, function(_, val)
					kw:hide()
					if onApply then onApply(curSort, tostring(val or ""), curArchived) end
					return true
				end)
				local kb = Keyboard("keyboard", "qwerty", ti)
				local backspace = Keyboard.backspace()
				local group = Group("keyboard_textinput", { textinput = ti, backspace = backspace })
				kw:addWidget(group)
				kw:addWidget(kb)
				kw:focusWidget(group)
				self:tieAndShowWindow(kw)
				return EVENT_CONSUME
			end,
		},
	}
	if curQ and curQ ~= "" then
		table.insert(items, {
			text = _T(self, "TRMAPP_PC_CLEAR_SEARCH"),
			sound = "WINDOWSHOW",
			callback = function()
				w:hide()
				if onApply then onApply(curSort, "", curArchived) end
				return EVENT_CONSUME
			end,
		})
	end
	if self._pcCanDel2 then
		table.insert(items, {
			text = curArchived and _T(self, "TRMAPP_PC_HIDE_ARCHIVED") or _T(self, "TRMAPP_PC_SHOW_ARCHIVED"),
			sound = "WINDOWSHOW",
			callback = function()
				w:hide()
				if onApply then onApply(curSort, curQ, not curArchived) end
				return EVENT_CONSUME
			end,
		})
	end
	local sorts = {
		{ key = "newest",   tok = "TRMAPP_PC_SORT_NEWEST" },
		{ key = "oldest",   tok = "TRMAPP_PC_SORT_OLDEST" },
		{ key = "shortest", tok = "TRMAPP_PC_SORT_SHORTEST" },
		{ key = "longest",  tok = "TRMAPP_PC_SORT_LONGEST" },
		{ key = "title",    tok = "TRMAPP_PC_SORT_TITLE" },
	}
	for _, s in ipairs(sorts) do
		local prefix = (curSort == s.key) and "* " or ""
		table.insert(items, {
			text = prefix .. _T(self, s.tok),
			sound = "WINDOWSHOW",
			callback = function()
				w:hide()
				if onApply then onApply(s.key, curQ, curArchived) end
				return EVENT_CONSUME
			end,
		})
	end
	local menu = SimpleMenu("menu", items)
	w:addWidget(menu)
	self:tieAndShowWindow(w)
end

function _confirmPocketClearUpNext(self, accOverride, onDone)
	local w = Window("text_list", _T(self, "TRMAPP_PC_CLEAR_QUEUE_TITLE"))
	local menu = SimpleMenu("menu", {
		{
			text = _T(self, "TRMAPP_PC_CLEAR_QUEUE_CONFIRM"),
			sound = "WINDOWSHOW",
			callback = function()
				local cmd = { "trm", "pc_upnext", "op:clear", "confirm:1" }
				if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end
				self:_rpc(cmd, function(d, err)
					w:hide()
					if err or not d or tonumber(d.ok) ~= 1 then
						self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(err or "")))
						return
					end
					self:_toast(_T(self, "TRMAPP_PC_QUEUE_CLEARED"))
					if onDone then onDone() end
				end, true)
				return EVENT_CONSUME
			end,
		},
		{
			text = _T(self, "TRMAPP_BTN_CANCEL"),
			sound = "WINDOWHIDE",
			callback = function()
				w:hide()
				return EVENT_CONSUME
			end,
		},
	})
	menu:setHeaderWidget(Textarea("help_text", _T(self, "TRMAPP_PC_CLEAR_QUEUE_MSG")))
	w:addWidget(menu)
	self:tieAndShowWindow(w)
end

function _openPocketShowNotes(self, ep, accOverride)
	local w = Window("text_list", tostring(ep.title or _T(self, "TRMAPP_PC_SHOW_NOTES")))
	local ta = Textarea("text", _T(self, "TRMAPP_PC_LOADING"))
	w:addWidget(ta)
	self:tieAndShowWindow(w)

	local cmd = {
		"trm", "pc_episode_info",
		"uuid:" .. tostring(ep.uuid or ""),
		"podcast:" .. tostring(ep.podcast_uuid or ""),
	}
	if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end
	self:_rpc(cmd, function(d, err)
		if err or not d then
			ta:setValue(_T(self, "TRMAPP_ERR_PREFIX", tostring(err or "")))
			return
		end
		local txt = _pcCleanShowNotes(d.show_notes)
		if txt == "" then txt = _T(self, "TRMAPP_PC_NO_SHOW_NOTES") end
		ta:setValue(txt)
	end, true)
end

function _openPocketEpChapters(self, ep, accOverride)
	local w = Window("text_list", _T(self, "TRMAPP_BTN_CHAPTERS"))
	local menu = SimpleMenu("menu", { { text = _T(self, "TRMAPP_PC_LOADING") } })
	w:addWidget(menu)
	self:tieAndShowWindow(w)

	local cmd = {
		"trm", "pc_episode_info",
		"uuid:" .. tostring(ep.uuid or ""),
		"podcast:" .. tostring(ep.podcast_uuid or ""),
	}
	if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end
	self:_rpc(cmd, function(d, err)
		if err or not d then
			menu:setItems({ { text = _T(self, "TRMAPP_ERR_PREFIX", tostring(err or "")) } })
			return
		end
		local items = {}
		for i, ch in ipairs(d.chapters_loop or {}) do
			local st = math.max(0, math.floor(tonumber(ch.start) or 0))
			local chTitle = tostring(ch.title or "")
			if chTitle == "" then chTitle = _T(self, "TRMAPP_CHAPTER_NUM", i) end
			table.insert(items, {
				text = _fmtHMS(st) .. " " .. chTitle,
				sound = "WINDOWSHOW",
				callback = function()
					w:hide()
					if self.sess.active and self.sess.source == "pocket" and self._pcLastPlayedUuid == tostring(ep.uuid or "") then
						self:_rpc({ "trm", "seek", "pos:" .. tostring(st) }, function()
							self:_toast(_T(self, "TRMAPP_TOAST_JUMPED_TO", _fmtHMS(st)))
							self:openNowPlaying()
						end, true)
					else
						self:_playPocketEp(ep, accOverride, st)
					end
					return EVENT_CONSUME
				end,
			})
		end
		if #items == 0 then
			table.insert(items, { text = _T(self, "TRMAPP_PC_NO_CHAPTERS") })
		end
		menu:setItems(items)
	end, true)
end

function _openPocketEpActions(self, ep, accOverride, ctx)
	ctx = ctx or {}
	local w = Window("text_list", _T(self, "TRMAPP_PC_EP_ACTIONS"))
	local items = {
		{
			text = _T(self, "TRMAPP_BTN_PLAY"),
			sound = "WINDOWSHOW",
			callback = function()
				w:hide()
				self:_playPocketEp(ep, accOverride)
				return EVENT_CONSUME
			end,
		},
	}

	if self._pcCanDel2 then
		table.insert(items, {
			text = _T(self, "TRMAPP_PC_SHOW_NOTES"),
			sound = "WINDOWSHOW",
			callback = function()
				w:hide()
				self:_openPocketShowNotes(ep, accOverride)
				return EVENT_CONSUME
			end,
		})
		table.insert(items, {
			text = _T(self, "TRMAPP_BTN_CHAPTERS"),
			sound = "WINDOWSHOW",
			callback = function()
				w:hide()
				self:_openPocketEpChapters(ep, accOverride)
				return EVENT_CONSUME
			end,
		})
	end

	if self._pcCanDel2 and (not self._pcLocked) then
		local function runUpNext(op, extra)
			local cmd = { "trm", "pc_upnext", "op:" .. op, "uuid:" .. tostring(ep.uuid or "") }
			if extra then
				for _, kv in ipairs(extra) do table.insert(cmd, kv) end
			end
			if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end
			self:_rpc(cmd, function(d, err)
				w:hide()
				if err or not d or tonumber(d.ok) ~= 1 then
					self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(err or "")))
					return
				end
				self:_toast(_T(self, "TRMAPP_PC_QUEUE_UPDATED"))
				if ctx.onChanged then ctx.onChanged() end
			end, true)
		end

		local function runEpState(field, val)
			local cmd = {
				"trm", "pc_ep_state",
				"uuid:" .. tostring(ep.uuid or ""),
				"podcast:" .. tostring(ep.podcast_uuid or ""),
				field .. ":" .. tostring(val),
			}
			local dur = tonumber(ep.duration) or 0
			if dur > 0 then table.insert(cmd, "duration:" .. tostring(math.floor(dur))) end
			if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end
			self:_rpc(cmd, function(d, err)
				w:hide()
				if err or not d or tonumber(d.ok) ~= 1 then
					self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(err or "")))
					return
				end
				if d.status ~= nil then ep.status = tonumber(d.status) or ep.status
				elseif field == "played" then ep.status = (val == 1) and 3 or 1 end
				if d.starred ~= nil then ep.starred = tonumber(d.starred) or 0
				elseif field == "starred" then ep.starred = val end
				if d.archived ~= nil then ep.archived = tonumber(d.archived) or 0
				elseif field == "archived" then ep.archived = val end
				self:_toast(_T(self, "TRMAPP_PC_UPDATED"))
				if ctx.onChanged then ctx.onChanged() end
			end, true)
		end

		if ctx.fromTab == "up_next" then
			table.insert(items, {
				text = _T(self, "TRMAPP_PC_MOVE_UP"),
				sound = "WINDOWSHOW",
				callback = function() runUpNext("move", { "dir:up" }); return EVENT_CONSUME end,
			})
			table.insert(items, {
				text = _T(self, "TRMAPP_PC_MOVE_DOWN"),
				sound = "WINDOWSHOW",
				callback = function() runUpNext("move", { "dir:down" }); return EVENT_CONSUME end,
			})
			table.insert(items, {
				text = _T(self, "TRMAPP_PC_MOVE_TOP"),
				sound = "WINDOWSHOW",
				callback = function() runUpNext("move", { "dir:top" }); return EVENT_CONSUME end,
			})
			table.insert(items, {
				text = _T(self, "TRMAPP_PC_REMOVE_UPNEXT"),
				sound = "WINDOWSHOW",
				callback = function() runUpNext("remove"); return EVENT_CONSUME end,
			})
		else
			local addExtra = {}
			if ep.podcast_uuid and ep.podcast_uuid ~= "" then table.insert(addExtra, "podcast:" .. tostring(ep.podcast_uuid)) end
			if ep.title and ep.title ~= "" then table.insert(addExtra, "title:" .. tostring(ep.title)) end
			if ep.url and ep.url ~= "" then table.insert(addExtra, "url:" .. tostring(ep.url)) end
			if ep.published and ep.published ~= "" then table.insert(addExtra, "published:" .. tostring(ep.published)) end
			table.insert(items, {
				text = _T(self, "TRMAPP_PC_PLAY_NEXT"),
				sound = "WINDOWSHOW",
				callback = function() runUpNext("play_next", addExtra); return EVENT_CONSUME end,
			})
			table.insert(items, {
				text = _T(self, "TRMAPP_PC_PLAY_LAST"),
				sound = "WINDOWSHOW",
				callback = function() runUpNext("play_last", addExtra); return EVENT_CONSUME end,
			})
		end

		local isPlayed = (tonumber(ep.status) == 3)
		table.insert(items, {
			text = isPlayed and _T(self, "TRMAPP_PC_MARK_UNPLAYED") or _T(self, "TRMAPP_PC_MARK_PLAYED"),
			sound = "WINDOWSHOW",
			callback = function() runEpState("played", isPlayed and 0 or 1); return EVENT_CONSUME end,
		})
		local isStarred = (tonumber(ep.starred) == 1)
		table.insert(items, {
			text = isStarred and _T(self, "TRMAPP_PC_UNSTAR") or _T(self, "TRMAPP_PC_STAR"),
			sound = "WINDOWSHOW",
			callback = function() runEpState("starred", isStarred and 0 or 1); return EVENT_CONSUME end,
		})
		local isArchived = (tonumber(ep.archived) == 1)
		table.insert(items, {
			text = isArchived and _T(self, "TRMAPP_PC_UNARCHIVE") or _T(self, "TRMAPP_PC_ARCHIVE"),
			sound = "WINDOWSHOW",
			callback = function() runEpState("archived", isArchived and 0 or 1); return EVENT_CONSUME end,
		})
	end

	if ctx.podInfo then
		table.insert(items, {
			text = _T(self, "TRMAPP_PC_ABOUT_PODCAST"),
			sound = "WINDOWSHOW",
			callback = function()
				w:hide()
				self:_openPocketPodcastInfo(ctx.podInfo, accOverride, ctx.onSubChanged)
				return EVENT_CONSUME
			end,
		})
	elseif ep.podcast_uuid and ep.podcast_uuid ~= "" and tostring(ep.podcast_uuid) ~= tostring(ctx.podUuid or "") then
		table.insert(items, {
			text = _T(self, "TRMAPP_PC_OPEN_PODCAST"),
			sound = "WINDOWSHOW",
			callback = function()
				w:hide()
				self:_openPocketPodcast(ep.podcast_uuid, ep.podcast_title, accOverride)
				return EVENT_CONSUME
			end,
		})
	end
	local menu = SimpleMenu("menu", items)
	w:addWidget(menu)
	self:tieAndShowWindow(w)
end

function _playPocketEp(self, ep, accOverride, startPos)
	self:_toast(_T(self, "TRMAPP_STARTING", tostring(ep.title or "episode")))
	local posVal = (startPos ~= nil) and startPos or (ep.pos or 0)
	local cmd = {
		"trm", "pc_play",
		"uuid:" .. tostring(ep.uuid or ""),
		"podcast:" .. tostring(ep.podcast_uuid or ""),
		"title:" .. tostring(ep.title or "Episode"),
		"pod_title:" .. tostring(ep.podcast_title or "Pocket Casts"),
		"pos:" .. tostring(posVal),
		"duration:" .. tostring(ep.duration or 0),
	}
	if ep.url and ep.url ~= "" then table.insert(cmd, "url:" .. tostring(ep.url)) end
	if accOverride and accOverride ~= "" then table.insert(cmd, "acc:" .. accOverride) end
	self:_rpc(cmd, function(_, err)
		if err then self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(err)))
		else
			self._pcLastPlayedUuid = tostring(ep.uuid or "")
			self.undoPos = nil
			self:openNowPlaying()
		end
	end, true)
end

------------------------------------------------------------------------
-- 6. NRK RADIO-APPEN PÅ TOUCH (DIREKTE, KATEGORIER/HØRESPILL, SERIER, SØK)
------------------------------------------------------------------------

function openNrkApp(self)
	local w = Window("text_list", "NRK Radio")
	local menu = SimpleMenu("menu", {
		{
			text = _T(self, "TRMAPP_NRK_MY_FAVS"),
			sound = "WINDOWSHOW",
			callback = function() self:_openNrkFavs(); return EVENT_CONSUME end,
		},
		{
			text = _T(self, "TRMAPP_NRK_LIVE_MENU"),
			sound = "WINDOWSHOW",
			callback = function() self:_openNrkLiveList(); return EVENT_CONSUME end,
		},
		{
			text = _T(self, "TRMAPP_NRK_CATS_MENU"),
			sound = "WINDOWSHOW",
			callback = function() self:_openNrkPagesRoot(); return EVENT_CONSUME end,
		},
		{
			text = _T(self, "TRMAPP_NRK_SEARCH_MENU"),
			sound = "WINDOWSHOW",
			callback = function() self:_openNrkSearchInput(); return EVENT_CONSUME end,
		},
	})
	w:addWidget(menu)
	self:tieAndShowWindow(w)
	return w
end

-- Favorittene settes på NRK-pluginens side i Lyrion (Innstillinger > Avansert) (punkt 7)
function _openNrkFavs(self)
	local w = Window("text_list", _T(self, "TRMAPP_NRK_MY_FAVS"))
	local menu = SimpleMenu("menu", { { text = _T(self, "TRMAPP_NRK_LOADING_FAVS") } })
	w:addWidget(menu)
	self:tieAndShowWindow(w)

	self:_rpc({ "trm", "nrk_favs" }, function(d, err)
		local items = {}
		for _, f in ipairs((not err and d and d.favs_loop) or {}) do
			local navn = tostring(f.name or f.ref)
			if f.kind == "nrk_live" then
				table.insert(items, {
					text = navn .. "\n" .. _T(self, "TRMAPP_BTN_LIVE"),
					sound = "WINDOWSHOW",
					callback = function()
						self:_toast(_T(self, "TRMAPP_STARTING", navn))
						self:_rpc({ "trm", "nrk_play_live", "id:" .. tostring(f.ref) }, function(_, e)
							if e then self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(e)))
							else self:openNowPlaying() end
						end, true)
						return EVENT_CONSUME
					end,
				})
			elseif f.ref and f.ref ~= "" then
				table.insert(items, {
					text = navn .. "\n" .. (tostring(f.ref):match("^serie:") and _T(self, "TRMAPP_SERIES_SINGLE") or _T(self, "TRMAPP_PODCAST")),
					sound = "WINDOWSHOW",
					callback = function() self:_openNrkSeries(tostring(f.ref), navn); return EVENT_CONSUME end,
				})
			end
		end
		if #items == 0 then
			items = { { text = err and (_T(self, "TRMAPP_NRK_FAVS_ERR") .. "\n" .. tostring(err))
				or (_T(self, "TRMAPP_NRK_NO_FAVS_TITLE") .. "\n" .. _T(self, "TRMAPP_NRK_NO_FAVS_HINT")) } }
		end
		menu:setItems(items)
	end, false)
end

function _openNrkLiveList(self)
	local w = Window("text_list", _T(self, "TRMAPP_NRK_LIVE_TITLE"))
	local menu = SimpleMenu("menu", { { text = _T(self, "TRMAPP_NRK_LOADING_CHANNELS") } })
	w:addWidget(menu)
	self:tieAndShowWindow(w)

	self:_rpc({ "trm", "nrk_live" }, function(d)
		local items = {}
		for _, c in ipairs((d and d.channels_loop) or {}) do
			table.insert(items, {
				text = tostring(c.name),
				sound = "WINDOWSHOW",
				callback = function()
					self:_toast(_T(self, "TRMAPP_STARTING", tostring(c.name)))
					self:_rpc({ "trm", "nrk_play_live", "id:" .. tostring(c.id) }, function(_, err)
						if err then self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(err)))
						else self:openNowPlaying() end
					end, true)
					return EVENT_CONSUME
				end,
			})
		end
		menu:setItems(items)
	end, false)
end

function _openNrkPagesRoot(self)
	local w = Window("text_list", _T(self, "TRMAPP_NRK_CATS_TITLE"))
	local menu = SimpleMenu("menu", { { text = _T(self, "TRMAPP_NRK_LOADING_CATS") } })
	w:addWidget(menu)
	self:tieAndShowWindow(w)

	self:_rpc({ "trm", "nrk_pages" }, function(d, err)
		if err or not d then
			menu:setItems({ { text = _T(self, "TRMAPP_NRK_PAGES_ERR") } })
			return
		end
		local items = {}
		for _, p in ipairs(d.items_loop or {}) do
			table.insert(items, {
				text = tostring(p.title),
				sound = "WINDOWSHOW",
				callback = function()
					self:openNrkCategory(p.id, p.title)
					return EVENT_CONSUME
				end,
			})
		end
		menu:setItems(items)
	end, false)
end

-- searchWord: NRK only has Norwegian content, so the fallback search must not use the translated title
function openNrkCategory(self, pageId, title, searchWord)
	local w = Window("play_list", tostring(title or "NRK"))
	local menu = SimpleMenu("menu", { { text = _T(self, "TRMAPP_NRK_LOADING_PROGS") .. "\n" .. tostring(title or "") } })
	w:addWidget(menu)
	self:tieAndShowWindow(w)

	self:_rpc({ "trm", "nrk_pages", "page:" .. tostring(pageId) }, function(d, err)
		if err or not d or #(d.items_loop or {}) == 0 then
			-- Fallback: søk på kategorinavnet hvis side-ID-en ikke fantes
			self:_runNrkSearchResults(searchWord or title or pageId, menu)
			return
		end
		local items = {}
		for _, it in ipairs(d.items_loop or {}) do
			local sid = (it.kind == "series") and ("serie:" .. tostring(it.id)) or tostring(it.id)
			table.insert(items, {
				text = tostring(it.title) .. "\n" .. tostring(it.section or it.kind or "NRK Radio"),
				sound = "WINDOWSHOW",
				callback = function()
					self:_openNrkSeries(sid, it.title)
					return EVENT_CONSUME
				end,
			})
		end
		menu:setItems(items)
	end, false)
	return w
end

function _openNrkSeries(self, seriesOrPodId, title)
	local w = Window("play_list", tostring(title or seriesOrPodId))
	local menu = SimpleMenu("menu", { { text = _T(self, "TRMAPP_LOADING_EPISODES") .. "\n" .. _T(self, "TRMAPP_PLEASE_WAIT") } })
	w:addWidget(menu)
	self:tieAndShowWindow(w)

	self:_rpc({ "trm", "nrk_series", "id:" .. tostring(seriesOrPodId) }, function(d, err)
		if err or not d then
			menu:setItems({ { text = _T(self, "TRMAPP_NRK_NO_EPISODES_FOUND") .. "\n" .. tostring(err or "") } })
			return
		end
		if d.title then w:setTitle(tostring(d.title)) end
		local items = {}
		for _, ep in ipairs(d.episodes_loop or {}) do
			local dur = tonumber(ep.duration) or 0
			local sub = (dur > 0 and (_fmtHMS(dur) .. " · ") or "") .. tostring(ep.subtitle or "")
			table.insert(items, {
				text = tostring(ep.title) .. "\n" .. sub,
				sound = "WINDOWSHOW",
				callback = function()
					self:_toast(_T(self, "TRMAPP_STARTING", tostring(ep.title)))
					self:_rpc({ "trm", "nrk_play_ep", "pod:" .. tostring(ep.pod or seriesOrPodId), "id:" .. tostring(ep.id) }, function(_, perr)
						if perr then self:_toast(_T(self, "TRMAPP_ERR_PREFIX", tostring(perr)))
						else
							self.undoPos = nil
							self:openNowPlaying()
						end
					end, true)
					return EVENT_CONSUME
				end,
			})
		end
		if #items == 0 then
			table.insert(items, { text = _T(self, "TRMAPP_NRK_NO_AVAIL_EPISODES") .. "\n" })
		end
		menu:setItems(items)
	end, false)
end

function _openNrkSearchInput(self)
	local w = Window("text_list", _T(self, "TRMAPP_NRK_SEARCH_TITLE"))
	local v = Textinput.textValue("", 1, 60)
	local ti = Textinput("textinput", v, function(_, val)
		local q = tostring(val)
		if q ~= "" then
			w:hide()
			local rw = Window("play_list", _T(self, "TRMAPP_SEARCH_RESULTS", q))
			local menu = SimpleMenu("menu", { { text = _T(self, "TRMAPP_NRK_SEARCHING") .. "\n" .. q } })
			rw:addWidget(menu)
			self:tieAndShowWindow(rw)
			self:_runNrkSearchResults(q, menu)
		end
		return true
	end)
	local kb = Keyboard("keyboard", "qwerty", ti)
	local backspace = Keyboard.backspace()
	local group = Group("keyboard_textinput", { textinput = ti, backspace = backspace })
	w:addWidget(group)
	w:addWidget(kb)
	w:focusWidget(group)
	self:tieAndShowWindow(w)
end

function _runNrkSearchResults(self, q, menu)
	self:_rpc({ "trm", "nrk_search", "q:" .. tostring(q) }, function(d, err)
		if err or not d then
			menu:setItems({ { text = _T(self, "TRMAPP_SEARCH_FAILED") .. "\n" .. tostring(err or "") } })
			return
		end
		local items = {}
		for _, h in ipairs(d.hits_loop or {}) do
			table.insert(items, {
				text = tostring(h.title) .. "\n" .. tostring(h.subtitle or h.kind or ""),
				sound = "WINDOWSHOW",
				callback = function()
					if h.kind == "channel" then
						self:_rpc({ "trm", "nrk_play_live", "id:" .. tostring(h.id) }, function() self:openNowPlaying() end, true)
					elseif h.kind == "episode" then
						self:_rpc({ "trm", "nrk_play_ep", "id:" .. tostring(h.id) }, function() self:openNowPlaying() end, true)
					elseif h.kind == "series" then
						self:_openNrkSeries("serie:" .. tostring(h.id), h.title)
					else
						self:_openNrkSeries(tostring(h.id), h.title)
					end
					return EVENT_CONSUME
				end,
			})
		end
		if #items == 0 then
			table.insert(items, { text = _T(self, "TRMAPP_SEARCH_NO_HITS", tostring(q)) .. "\n" .. _T(self, "TRMAPP_SEARCH_TRY_ANOTHER") })
		end
		menu:setItems(items)
	end, false)
end

------------------------------------------------------------------------
-- 7. ROON-MODUS MED 1-TRYKKS «<- TILBAKE TIL TRM (LYRION)»
------------------------------------------------------------------------

function _ensurePollIps(self, lyrionIp, roonIp)
	pcall(function()
		local choose = appletManager:loadApplet("ChooseMusicSource")
		if not choose then return end
		local cs = choose:getSettings()
		cs.poll = cs.poll or {}
		cs.poll["255.255.255.255"] = "255.255.255.255"
		if type(lyrionIp) == "string" and lyrionIp ~= "" then cs.poll[lyrionIp] = lyrionIp end
		if type(roonIp) == "string" and roonIp ~= "" then cs.poll[roonIp] = roonIp end
		appletManager:callService("setPollList", cs.poll)
		choose:storeSettings()
		appletManager:callService("discoverPlayers")
	end)
end

-- Roon skal bare være i lista over servere Touch-en leter etter mens Roon er valgt
function _fjernRoonFraPoll(self, roonIp)
	pcall(function()
		local choose = appletManager:loadApplet("ChooseMusicSource")
		if not choose then return end
		local cs = choose:getSettings()
		if cs.poll and roonIp and cs.poll[roonIp] then
			cs.poll[roonIp] = nil
			appletManager:callService("setPollList", cs.poll)
			choose:storeSettings()
		end
	end)
end

-- Kalles fra TrmAppMeta ved oppstart og hvert minutt: er ikke Roon valgt, skal Touch-en stå mot Lyrion
function trmStartLyrion(self, oppstart)
	local st = self:getSettings()
	if type(st["roon_ip"]) ~= "string" then st["roon_ip"] = ""; self:storeSettings() end
	local roonIp   = st["roon_ip"]
	local lyrionIp = st["lyrion_ip"] or ""
	if lyrionIp == "" then
		pcall(function() self:_server() end)
		lyrionIp = st["lyrion_ip"] or ""
	end
	if oppstart and st["roon_valgt"] then
		st["roon_valgt"] = false
		self:storeSettings()
	end
	if st["roon_valgt"] then return end
	if roonIp ~= "" then self:_fjernRoonFraPoll(roonIp) end
	local lp = Player:getLocalPlayer()
	local srv = lp and lp:getSlimServer()
	local host = srv and string.match(srv:getIpPort() or "", "^([^:]+)")
	if roonIp ~= "" and host == roonIp and lyrionIp ~= "" then
		self:_switchLocalPlayerToIp(lyrionIp, function() end)
		return
	end
	pcall(function() self:_navnevakt(lp, srv) end)
end

-- Navnevakt: Roon melder Touch-en som «Squeezebox Touch». Havner Touch-en på Roon
-- (f.eks. etter et wifi-brudd), lagrer den det navnet, og sender det til Lyrion når den kommer
-- tilbake. Vakten husker siste egne navn (lyrion_navn) og gir det tilbake hvis navnet er et
-- standardnavn. Den reagerer bare på standardnavn, så et bevisst nytt navn blir stående.
function _navnevakt(self, lp, srv)
	if not lp or not srv or not srv:isConnected() or not lp:isConnected() then return end
	local navn = lp.info and lp.info.name
	local st = self:getSettings()
	local standard = (type(navn) ~= "string") or navn == ""
		or string.match(navn, "^Squeezebox Touch") ~= nil
		or string.match(navn, "^Squeezebox %x+$") ~= nil
	if not standard then
		if st["lyrion_navn"] ~= navn then
			st["lyrion_navn"] = navn
			self:storeSettings()
		end
	elseif type(st["lyrion_navn"]) == "string" and st["lyrion_navn"] ~= "" then
		log:warn("TrmApp navnevakt: ", tostring(navn), " -> ", st["lyrion_navn"])
		srv:userRequest(function() end, lp:getId(), { "name", st["lyrion_navn"] })
	end
end

function _findServerByIp(targetIp)
	for _, srv in SlimServer:iterate() do
		local ipPort = srv:getIpPort() or ""
		local host = string.match(ipPort, "^([^:]+)") or ipPort
		if host == targetIp then
			return srv
		end
	end
	return nil
end

function _switchLocalPlayerToIp(self, targetIp, onResult)
	local lp = Player:getLocalPlayer() or Player:getCurrentPlayer()
	if not lp then
		if onResult then onResult(false, _T(self, "TRMAPP_ERR_NO_LOCAL_PLAYER")) end
		return
	end
	local attempts = 0
	local tryConnect
	tryConnect = function()
		attempts = attempts + 1
		pcall(function() appletManager:callService("discoverPlayers") end)
		local srv = _findServerByIp(targetIp)
		if srv then
			pcall(function() srv:connect() end)
			-- Koble SlimProto direkte til ny server. connectToServer() ber den gamle serveren om å
			-- flytte spilleren («connect»-kommando), og det gjør ikke Roon, så da satt Touch-en fast der.
			local ok = pcall(function()
				if lp.slimproto then
					srv:addLocallyRequestedServer(srv)
					lp.slimproto:disconnect()
					lp.slimproto:connect(srv)
				else
					lp:connectToServer(srv)
				end
			end)
			-- Bevar valgt fjernspiller (f.eks. Touch -> Boom) når lokal SlimProto flyttes
			local cp = Player:getCurrentPlayer()
			if not cp or cp == lp then
				pcall(function() Player:setCurrentPlayer(lp) end)
			end
			if onResult then onResult(ok, ok and _T(self, "TRMAPP_CONNECTED_TO", targetIp) or _T(self, "TRMAPP_ERR_SWITCH_SERVER")) end
			return
		end
		if attempts < 8 then
			Timer(700, tryConnect, true):start()
		else
			if onResult then onResult(false, _T(self, "TRMAPP_ERR_SERVER_NOT_FOUND", tostring(targetIp))) end
		end
	end
	tryConnect()
end

function openRoonMode(self, roonIpArg)
	-- Husk Lyrion-IP før vi forlater Pi-en!
	self:_server()
	local lyrionIp = self:getSettings()["lyrion_ip"] or ""
	-- Fra en meny kommer menypunktet (en tabell) som argument: bruk bare en ekte IP-tekst
	local lagret   = self:getSettings()["roon_ip"]
	if type(lagret) ~= "string" then lagret = "" end
	local roonIp   = (type(roonIpArg) == "string" and roonIpArg:match("^%d+%.%d+%.%d+%.%d+$")) and roonIpArg or lagret
	if roonIp == "" then
		self:_toast(_T(self, "TRMAPP_ROON_SET_IP"), 3000)
		return
	end
	self:getSettings()["roon_ip"] = roonIp
	self:getSettings()["roon_valgt"] = true
	self:storeSettings()

	self:_ensurePollIps(lyrionIp, roonIp)

	local statusMsg = _T(self, "TRMAPP_ROON_CONNECTING", roonIp)
	local w = Window("trm_roon")
	w:setShowFrameworkWidgets(false)

	local bReturn = { x = 6,   y = 4,   w = 224, h = 32 }
	local bVolM   = { x = 16,  y = 216, w = 100, h = 44 }
	local bPause  = { x = 126, y = 216, w = 228, h = 44 }
	local bVolP   = { x = 364, y = 216, w = 100, h = 44 }

	local canvas = Canvas("roon_canvas", function(screen)
		pcall(function()
			screen:filledRectangle(0, 0, 480, 272, 0x0B0C14FF)
			_box(screen, 0, 0, 480, 40, C_INDIGO, C_LINE)

			_box(screen, bReturn.x, bReturn.y, bReturn.w, bReturn.h, C_BLUE, C_WHITE)
			_drawTxt(screen, self.f13, C_WHITE, _T(self, "TRMAPP_ROON_BACK_LYRION"), bReturn.x, bReturn.y + 8, bReturn.w, "center")
			_drawTxt(screen, self.f14, C_WHITE, _T(self, "TRMAPP_ROON_MODE"), 240, 11, 228, "right")

			_box(screen, 16, 54, 96, 96, C_INDIGO, C_SKY)
			_drawTxt(screen, self.f22, C_WHITE, "ROON", 16, 86, 96, "center")
			_drawTxt(screen, self.f11, C_SKY, "24/96 FLAC", 16, 116, 96, "center")

			local lp = Player:getLocalPlayer() or Player:getCurrentPlayer()
			local curSrv = lp and lp:getSlimServer()
			local srvTxt = curSrv and (curSrv:getName() .. " (" .. tostring(curSrv:getIpPort()) .. ")") or statusMsg

			_drawTxt(screen, self.f12, C_SKY, _T(self, "TRMAPP_ROON_BITPERFECT"), 126, 56, 338, "left")
			_drawTxt(screen, self.f16, C_WHITE, statusMsg, 126, 78, 338, "left")
			_drawTxt(screen, self.f12, C_LIGHT, _T(self, "TRMAPP_ROON_ACTIVE_SERVER", srvTxt), 126, 108, 338, "left")
			_drawTxt(screen, self.r12, C_DIM, _T(self, "TRMAPP_ROON_HINT1"), 126, 134, 338, "left")
			_drawTxt(screen, self.r12, C_DIM, _T(self, "TRMAPP_ROON_HINT2"), 126, 152, 338, "left")

			_box(screen, bVolM.x,  bVolM.y,  bVolM.w,  bVolM.h,  C_BTN,    C_LINE)
			_box(screen, bPause.x, bPause.y, bPause.w, bPause.h, C_INDIGO, C_SKY)
			_box(screen, bVolP.x,  bVolP.y,  bVolP.w,  bVolP.h,  C_BTN,    C_LINE)
			_drawTxt(screen, self.f16, C_WHITE, "Vol -",        bVolM.x,  bVolM.y + 12,  bVolM.w,  "center")
			_drawTxt(screen, self.f16, C_WHITE, "Play / Pause", bPause.x, bPause.y + 12, bPause.w, "center")
			_drawTxt(screen, self.f16, C_WHITE, "Vol +",        bVolP.x,  bVolP.y + 12,  bVolP.w,  "center")
		end)
	end)
	w:addWidget(canvas)

	local pollT = Timer(2000, function() w:reDraw() end)
	w:addListener(EVENT_WINDOW_ACTIVE,   function() pollT:start(); return EVENT_UNUSED end)
	w:addListener(EVENT_WINDOW_INACTIVE, function() pollT:stop();  return EVENT_UNUSED end)

	-- Blokker skjermsparer mens Roon-skjermen er oppe, så returknappen aldri forsvinner (Hjem/Tilbake: se tilbakeTilLyrion)
	w:setAllowScreensaver(function() return false end)

	-- Retur til Lyrion: samme vei for den blå knappen og de fysiske Hjem-/Tilbake-tastene,
	-- så Roon-vinduet aldri lukkes mens roon_valgt står på (da ville Touch-en bli hengende på Roon).
	local returnerer = false
	local function tilbakeTilLyrion()
		if returnerer then return end
		returnerer = true
		statusMsg = _T(self, "TRMAPP_ROON_RECONNECTING", lyrionIp)
		w:reDraw()
		self:getSettings()["roon_valgt"] = false
		self:storeSettings()
		self:_fjernRoonFraPoll(roonIp)
		self:_switchLocalPlayerToIp(lyrionIp, function(ok, msg)
			self:_toast(ok and _T(self, "TRMAPP_ROON_BACK_TOAST") or msg)
			w:hide()
		end)
	end

	w:addListener(EVENT_KEY_PRESS | EVENT_KEY_HOLD, function(event)
		local k = event:getKeycode()
		if k == KEY_BACK or k == KEY_HOME then
			tilbakeTilLyrion()
			return EVENT_CONSUME
		end
		return EVENT_UNUSED
	end)
	for _, a in ipairs({ "back", "go_home", "go_home_or_now_playing" }) do
		w:addActionListener(a, self, function() tilbakeTilLyrion(); return EVENT_CONSUME end)
	end

	w:addListener(EVENT_MOUSE_PRESS, function(event)
		local x, y = event:getMouse()
		local lp = Player:getLocalPlayer() or Player:getCurrentPlayer()
		if _inside(bReturn, x, y) then
			tilbakeTilLyrion()
		elseif _inside(bPause, x, y) and lp then
			pcall(function() lp:send({ "pause" }) end)
		elseif (_inside(bVolM, x, y) or _inside(bVolP, x, y)) and lp then
			-- Roon tar ikke imot «mixer volume»-kommandoer: endre Touch-ens eget volum (som Roon også ser)
			local steg = _inside(bVolP, x, y) and 5 or -5
			pcall(function()
				local naa = tonumber(lp:getVolume())
				if not naa then
					-- Ukjent volum: ikke gjett, det kan bli mye høyere enn det var
					statusMsg = tostring(self:string("TRMAPP_VOLUME_WAIT"))
					w:reDraw()
					return
				end
				local v = math.max(0, math.min(100, math.abs(naa) + steg))
				if naa < 0 and steg < 0 and lp.volumeLocal then
					-- Dempet (negativt volum): volum ned senker nivået, men skal ikke slå på lyden
					lp:volumeLocal(-v, true)
					statusMsg = _T(self, "TRMAPP_VOL_MUTED", v)
				else
					lp:volume(v, true)
					statusMsg = _T(self, "TRMAPP_VOL", v)
				end
				w:reDraw()
			end)
		end
		return EVENT_CONSUME
	end)

	self:tieAndShowWindow(w)

	self:_switchLocalPlayerToIp(roonIp, function(ok, msg)
		statusMsg = ok and _T(self, "TRMAPP_ROON_READY", roonIp) or msg
		w:reDraw()
	end)
	return w
end
