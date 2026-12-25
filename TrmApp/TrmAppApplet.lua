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

local collectgarbage, ipairs, pairs, pcall, select, tostring, tonumber, type = collectgarbage, ipairs, pairs, pcall, select, tostring, tonumber, type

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
local _ins, _low, _gmatch = table.insert, string.lower, string.gmatch
local function _s(v) return tostring(v or "") end
local function _b(v) return tonumber(v) == 1 end
local function _trim(s) return _s(s):gsub("^%s+", ""):gsub("%s+$", "") end
local function _msg(self, t1, t2) return _T(self, t1) .. "\n" .. _T(self, t2) end

local function _pa(items, text, cb, cmCb, snd)
	local it = { text = text }
	if cb then it.sound = snd or "WINDOWSHOW"; it.callback = function() cb(); return EVENT_CONSUME end end
	if cmCb then it.cmCallback = function() cmCb(); return EVENT_CONSUME end end
	_ins(items, it)
end

local function _pc(cmd, acc)
	if acc and acc ~= "" then _ins(cmd, "acc:" .. acc) end
	return cmd
end

local function _pw(self, style, title, items, onPop)
	local w, m = Window(style, title), SimpleMenu("menu", items or {})
	w._alive = true
	w:addListener(EVENT_WINDOW_POP, function()
		w._alive = false
		if onPop then onPop() end
		m:setItems({})
		collectgarbage("step", 64)
		return EVENT_UNUSED
	end)
	w:addWidget(m); self:tieAndShowWindow(w)
	return w, m
end

local function _pwait(self)
	return { { text = _msg(self, "TRMAPP_PC_LOADING", "TRMAPP_PLEASE_WAIT") } }
end

local function _pok(self, cmd, acc, okTok, onOk, hideWin)
	self:_rpc(_pc(cmd, acc), function(d, err)
		if hideWin then hideWin:hide() end
		if err or not d or not _b(d.ok) then self:_toast(_T(self, "TRMAPP_ERR_PREFIX", _s(err))); return end
		if okTok then self:_toast(_T(self, okTok)) end
		if onOk then onOk(d) end
	end, true)
end

local function _pfld(self, op, kv, acc, okTok, onOk, hideWin)
	local cmd = { "trm", "pc_folder", op }
	for _, s in ipairs(kv) do _ins(cmd, s) end
	_pok(self, cmd, acc, okTok, onOk, hideWin)
end

local function _peinfo(self, ep, acc, cb)
	self:_rpc(_pc({ "trm", "pc_episode_info", "uuid:" .. _s(ep.uuid), "podcast:" .. _s(ep.podcast_uuid) }, acc), cb, true)
end

local function _pfetch(self, w, m, cmd, acc, onData)
	self:_rpc(_pc(cmd, acc), function(d, err)
		if not w._alive then return end
		if err or not d then m:setItems({ { text = _T(self, "TRMAPP_PC_ERR") .. "\n" .. _s(err) } }); return end
		local items = {}
		onData(d, items)
		if #items == 0 then _pa(items, _msg(self, "TRMAPP_PC_EMPTY_TITLE", "TRMAPP_PC_EMPTY_HINT")) end
		m:setItems(items)
	end, true)
end

local function _pplus(self, w, acc, onPlus)
	self:_rpc(_pc({ "trm", "pc_folders" }, acc), function(d, err)
		if not w._alive then return end
		self._pcHasPlus = (not err and d and _b(d.has_plus)) and true or false
		onPlus(self._pcHasPlus)
	end, true)
end

local function _ppod(self, items, p, sub, acc, cm)
	_pa(items, _s(p.title or _T(self, "TRMAPP_PODCAST")) .. "\n" .. _s(sub), function() self:_openPocketPodcast(p.uuid, p.title, acc) end, cm)
end

local function _pcLocalKidsMode()
	local ok, barn = pcall(function()
		local tf = appletManager and appletManager:isAppletLoaded("TileFavorites") and appletManager:getAppletInstance("TileFavorites")
		local st = tf and tf.getSettings and tf:getSettings()
		return st and _b(st["barn"])
	end)
	return (ok and barn) and true or false
end

local function _pcCleanText(s, maxLen)
	s = _trim(_s(s):gsub("<[^>]+>", " "):gsub("%s+", " "))
	return (maxLen and #s > maxLen) and (_chop(string.sub(s, 1, maxLen)) .. "...") or s
end

local function _pcCleanShowNotes(s)
	return _trim(_s(s):gsub("\r\n", "\n"):gsub("<[bB][rR]%s*/?>", "\n"):gsub("</[pP]>", "\n\n")
		:gsub("</[dD][iI][vV]>", "\n"):gsub("</[lL][iI]>", "\n"):gsub("<[lL][iI][^>]*>", "- ")
		:gsub("<[^>]+>", ""):gsub("&nbsp;", " "):gsub("&amp;", "&"):gsub("&lt;", "<")
		:gsub("&gt;", ">"):gsub("&quot;", "\""):gsub("&#39;", "'"):gsub("\n%s*\n%s*\n+", "\n\n"))
end

local function _pcEpSub(self, ep, base)
	local s = _s(base)
	if _b(ep.archived) then local t = _T(self, "TRMAPP_PC_ARCHIVED_TAG"); s = (s ~= "") and (s .. " · " .. t) or t end
	if _b(ep.starred) then s = (s ~= "") and ("★ " .. s) or "★" end
	return s
end

local function _pcEpInfo(self, ep, showPos)
	local pos, dur, info = tonumber(ep.pos) or 0, tonumber(ep.duration) or 0, _s(ep.podcast_title)
	if showPos and pos > 15 then info = (info ~= "" and (info .. " · ") or "") .. _T(self, "TRMAPP_RESUME") .. " " .. _fmtHMS(pos)
	elseif dur > 0 then info = (info ~= "" and (info .. " · ") or "") .. math.floor(dur / 60) .. " min" end
	return info
end

local function _pepr(self, items, ep, info, acc, ctx)
	_pa(items, _s(ep.title or "Episode") .. "\n" .. _pcEpSub(self, ep, info),
		function() self:_playPocketEp(ep, acc) end,
		function() self:_openPocketEpActions(ep, acc, ctx) end)
end

local function _pconf(self, title, msg, okLabel, onYes)
	local items, w, m = {}
	_pa(items, okLabel, function() onYes(w) end)
	_pa(items, _T(self, "TRMAPP_BTN_CANCEL"), function() w:hide() end, nil, "WINDOWHIDE")
	w, m = _pw(self, "text_list", title, items)
	m:setHeaderWidget(Textarea("help_text", msg))
end

local function _pinp(self, title, initVal, minLen, onSubmit)
	local w, minL = Window("text_list", title), minLen or 1
	local ti = Textinput("textinput", Textinput.textValue(initVal or "", minL, 60), function(_, val)
		local s = _s(val)
		if minL == 0 or s ~= "" then w:hide(); onSubmit(s) end
		return true
	end)
	local grp = Group("keyboard_textinput", { textinput = ti, backspace = Keyboard.backspace() })
	w:addWidget(grp); w:addWidget(Keyboard("keyboard", "qwerty", ti)); w:focusWidget(grp)
	self:tieAndShowWindow(w)
end

local PC_SORTS = {
	{ "newest", "TRMAPP_PC_SORT_NEWEST" }, { "oldest", "TRMAPP_PC_SORT_OLDEST" },
	{ "shortest", "TRMAPP_PC_SORT_SHORTEST" }, { "longest", "TRMAPP_PC_SORT_LONGEST" },
	{ "title", "TRMAPP_PC_SORT_TITLE" },
}

local function _pcSortLabel(self, k)
	for _, s in ipairs(PC_SORTS) do if s[1] == k then return _T(self, s[2]) end end
	return _T(self, "TRMAPP_PC_SORT_NEWEST")
end

local function _ppaged(self, style, title, buildCmd, extract, render, post, waitFn, errTok)
	local wait = waitFn or function() return _pwait(self) end
	local loaded, total, hasMore, loading, seq = {}, 0, false, false, 0
	local loadPage, rebuild, reload
	local w, m = _pw(self, style, title, wait(), function()
		seq, loaded = seq + 1, {}
		buildCmd, extract, render, post, loadPage, rebuild, reload = nil, nil, nil, nil, nil, nil, nil
	end)
	reload = function() if not w._alive then return end; loaded, total, hasMore = {}, 0, false; m:setItems(wait()); loadPage(0) end
	rebuild = function()
		if not w._alive then return end
		local items = {}
		local handled = render(items, loaded, rebuild, reload, w)
		if #loaded == 0 and not handled then
			_pa(items, _msg(self, "TRMAPP_PC_EMPTY_TITLE", "TRMAPP_PC_EMPTY_HINT"))
		elseif hasMore then
			local lbl = (total and total > #loaded) and _T(self, "TRMAPP_PC_LOAD_MORE_RANGE", #loaded + 1, math.min(#loaded + PC_BATCH, total), total) or _T(self, "TRMAPP_PC_LOAD_MORE")
			_pa(items, lbl, function() if not loading then loadPage(#loaded) end end)
		end
		if post then post(items, loaded, rebuild, reload, w) end
		m:setItems(items)
	end
	loadPage = function(offset)
		loading, seq = true, seq + 1
		local mySeq = seq
		self:_rpc(buildCmd(offset), function(d, err)
			if not w._alive or mySeq ~= seq then return end
			loading = false
			if err or not d then
				if offset == 0 then m:setItems({ { text = _T(self, errTok or "TRMAPP_PC_ERR") .. "\n" .. _s(err) } })
				else self:_toast(_T(self, "TRMAPP_ERR_PREFIX", _s(err))) end
				return
			end
			local rows, tot = extract(d, offset, w)
			for _, it in ipairs(rows or {}) do _ins(loaded, it) end
			total, hasMore = tot or tonumber(d.total) or #loaded, _b(d.has_more)
			rebuild()
		end, true)
	end
	loadPage(0)
	return w
end

function openPocketApp(self, acc)
	self._pcCanExplore, self._pcCanDiscover, self._pcCanDel2, self._pcCanDel3 = false, false, false, false
	self._pcHasPlus, self._pcLocked = nil, _pcLocalKidsMode()

	local base = {}
	for _, r in ipairs({
		{ "in_progress", "TRMAPP_PC_IN_PROGRESS_MENU", "TRMAPP_PC_IN_PROGRESS" },
		{ "up_next", "TRMAPP_PC_UP_NEXT_MENU" },
		{ "new_releases", "TRMAPP_PC_NEW_EPISODES", "TRMAPP_PC_NEW_EPISODES" },
		{ "subs", "TRMAPP_PC_MY_PODCASTS_MENU", "TRMAPP_PC_MY_PODCASTS" },
	}) do _pa(base, _T(self, r[2]), function() self:_openPocketTab(r[1], r[3] and _T(self, r[3]) or "Up Next", acc) end) end
	local w, m = _pw(self, "text_list", "Pocket Casts", base)

	local cans, appOk, rLock, bLock, bOk, pAcc, pending = {}, 1, false, false, false, "", 6
	local function gate()
		pending = pending - 1
		if pending > 0 or not w._alive then return end
		local locked, allowed = rLock or bLock or _pcLocalKidsMode(), (appOk ~= 0)
		local hasAcc = (acc and acc ~= "") or (pAcc ~= "")
		local canExp = cans.pc_search and allowed and hasAcc and (not locked)
		self._pcLocked, self._pcCanExplore = locked, canExp
		self._pcCanDiscover, self._pcCanDel3 = cans.pc_discover and canExp, cans.pc_playlists and canExp
		self._pcCanDel2 = cans.pc_ep_state and allowed and (hasAcc or not bOk)

		if not allowed then m:setItems({ { text = _msg(self, "TRMAPP_PC_UNAVAILABLE", "TRMAPP_PC_UNAVAILABLE_HINT") } })
		elseif bOk and not hasAcc then m:setItems({ { text = _msg(self, "TRMAPP_PC_NO_ACCOUNT", "TRMAPP_PC_NO_ACCOUNT_HINT") } })
		elseif canExp then
			local items = {}
			for _, it in ipairs(base) do _ins(items, it) end
			_pa(items, _T(self, "TRMAPP_PC_EXPLORE_MENU"), function() self:_openPocketExplore(acc) end)
			m:setItems(items)
		end
	end

	for _, k in ipairs({ "pc_search", "pc_discover", "pc_ep_state", "pc_playlists" }) do
		self:_rpc({ "can", "trm", k, "?" }, function(d) cans[k] = (d and _b(d._can)) or false; gate() end, false)
	end
	self:_rpc({ "trm", "rights" }, function(d)
		if d then
			if d.app_pocketcasts ~= nil then appOk = tonumber(d.app_pocketcasts) or 1 end
			if _b(d.lock_menu) then rLock = true end
		end
		gate()
	end, true)

	local p = self:_player()
	local bCmd = { "trm", "board" }
	if p and p:getId() and p:getId() ~= "" then _ins(bCmd, "mac:" .. p:getId()) end
	self:_rpc(bCmd, function(d, err)
		if not err and type(d) == "table" and (d.pocket_acc ~= nil or d.has_pocket ~= nil) then
			bOk, pAcc = true, (d.has_pocket == false or tonumber(d.has_pocket) == 0) and "" or _s(d.pocket_acc)
			if _b(d.lock_menu) then bLock = true end
		end
		gate()
	end, true)
	return w
end

function _openPocketExplore(self, acc)
	local w, m = _pw(self, "text_list", _T(self, "TRMAPP_PC_EXPLORE_TITLE"))
	local function rebuild(showFolders)
		local items = {}
		_pa(items, _T(self, "TRMAPP_PC_SEARCH_MENU"), function() _pinp(self, _T(self, "TRMAPP_PC_SEARCH_TITLE"), "", 1, function(q) self:_openPocketSearchResults(q, acc) end) end)
		if self._pcCanDiscover then _pa(items, _T(self, "TRMAPP_PC_DISCOVER_MENU"), function() self:_openPocketDiscover(acc) end) end
		if self._pcCanDel3 then
			_pa(items, _T(self, "TRMAPP_PC_FILTERS_MENU"), function() self:_openPocketPlaylists(acc) end)
			if showFolders then _pa(items, _T(self, "TRMAPP_PC_FOLDERS_MENU"), function() self:_openPocketFolders(acc) end) end
			_pa(items, _T(self, "TRMAPP_PC_STARRED"), function() self:_openPocketTab("starred", _T(self, "TRMAPP_PC_STARRED"), acc) end)
			_pa(items, _T(self, "TRMAPP_PC_HISTORY"), function() self:_openPocketTab("history", _T(self, "TRMAPP_PC_HISTORY"), acc) end)
		end
		m:setItems(items)
	end
	rebuild(self._pcHasPlus == true)
	if self._pcCanDel3 then _pplus(self, w, acc, rebuild) end
	return w
end

function _openPocketSearchResults(self, q, acc)
	local pods, eps
	local w, m = _pw(self, "play_list", _T(self, "TRMAPP_SEARCH_RESULTS", q), { { text = _T(self, "TRMAPP_PC_SEARCHING") .. "\n" .. q } }, function() pods, eps = nil, nil end)
	self:_rpc(_pc({ "trm", "pc_search", "q:" .. _s(q), "limit:" .. PC_BATCH }, acc), function(d, err)
		if not w._alive then return end
		if err or not d then m:setItems({ { text = _T(self, "TRMAPP_SEARCH_FAILED") .. "\n" .. _s(err) } }); return end
		pods, eps = d.podcasts_loop or {}, d.episodes_loop or {}
		local function rebuild()
			if not w._alive or not pods then return end
			local items = {}
			for _, p in ipairs(pods) do
				local sub = _T(self, "TRMAPP_PC_TAG_PODCAST") .. (_s(p.author) ~= "" and (" · " .. _s(p.author)) or "") .. (_b(p.subscribed) and (" · " .. _T(self, "TRMAPP_PC_SUBSCRIBED")) or "")
				_ppod(self, items, p, sub, acc)
			end
			for _, ep in ipairs(eps) do _pepr(self, items, ep, _pcEpInfo(self, ep, false), acc, { fromTab = "search", onChanged = rebuild }) end
			if #items == 0 then _pa(items, _T(self, "TRMAPP_SEARCH_NO_HITS", _s(q)) .. "\n" .. _T(self, "TRMAPP_SEARCH_TRY_ANOTHER")) end
			m:setItems(items)
		end
		rebuild()
	end, true)
end

local function _pmap(s)
	local t = {}
	for e in _gmatch(s, "[^;]+") do
		local ks, v = e:match("^([^=]+)=(.+)$")
		if ks then for k in _gmatch(ks, "[^|]+") do t[k] = v end end
	end
	return t
end

local PC_DISC = {
	head = _pmap(
		"featured=TRMAPP_PC_DISC_FEATURED;trending=TRMAPP_PC_DISC_TRENDING;popular=TRMAPP_PC_DISC_POPULAR;" ..
		"staff picks=TRMAPP_PC_DISC_STAFF_PICKS;you might like=TRMAPP_PC_DISC_MIGHT_LIKE;" ..
		"browse by category|categories=TRMAPP_PC_CATEGORIES_MENU;networks|podcast networks=TRMAPP_PC_DISC_NETWORKS;" ..
		"new & noteworthy=TRMAPP_PC_DISC_NEW_NOTE;featured episodes|fresh episodes=TRMAPP_PC_DISC_FEAT_EPS"
	),
	cat = _pmap(
		"arts=Kunst;business=Næringsliv;comedy=Humor;education=Utdanning;leisure=Fritid;government=Myndigheter;" ..
		"health & fitness|health=Helse og trening;kids & family|family=Barn og familie;music=Musikk;news=Nyheter;" ..
		"religion & spirituality|spirituality=Religion og livssyn;science=Vitenskap;society & culture|culture=Samfunn og kultur;" ..
		"sports=Sport;technology=Teknologi;tv & film=TV og film;fiction=Fiksjon;history=Historie;true crime=Krim"
	),
	reg = _pmap(
		"at|austria=Østerrike;be|belgium=Belgia;br|brazil=Brasil;ch|switzerland=Sveits;cn|china=Kina;" ..
		"cz|czechia|czech republic=Tsjekkia;de|germany=Tyskland;dk|denmark=Danmark;es|spain=Spania;fr|france=Frankrike;" ..
		"gb|united kingdom|uk=Storbritannia;global|worldwide=Hele verden;hk|hong kong=Hongkong;ie|ireland=Irland;" ..
		"it|italy=Italia;kr|south korea=Sør-Korea;nl|netherlands=Nederland;no|norway=Norge;ph|philippines=Filippinene;" ..
		"pl|poland=Polen;pt|portugal=Portugal;ru|russia=Russland;sa|saudi arabia=Saudi-Arabia;se|sweden=Sverige;" ..
		"tr|turkey|türkiye=Tyrkia;ua|ukraine=Ukraina;us|united states|usa=USA;za|south africa=Sør-Afrika"
	),
}

local function _pcIsBareRec(s)
	local lc = _low(_trim(s))
	return lc == "loved by listeners of" or lc == "because you like" or lc == "likt av lyttere av" or lc == "likt av lyttere på" or lc == "fordi du liker"
end

function _pcLocalizeRegion(self, code, name)
	local raw = _s(name or code)
	if _T(self, "TRMAPP_LANG_CODE") ~= "NO" then return raw end
	if code and code ~= "" then local v = PC_DISC.reg[_low(_s(code))]; if v then return v end end
	return PC_DISC.reg[_low(_trim(name))] or raw
end

function _pcLocalizeCategory(self, name)
	local raw = _s(name)
	if _T(self, "TRMAPP_LANG_CODE") ~= "NO" then return raw end
	return PC_DISC.cat[_low(_trim(raw))] or raw
end

function _pcLocalizeDiscoverTitle(self, title)
	local raw = _s(title)
	if _T(self, "TRMAPP_LANG_CODE") ~= "NO" or raw == "" then return raw end
	local t = _trim(raw)
	local lc = _low(t)
	if PC_DISC.head[lc] then return _T(self, PC_DISC.head[lc]) end
	if PC_DISC.cat[lc] then return PC_DISC.cat[lc] end
	if lc:sub(1, 16) == "most popular in " then return _T(self, "TRMAPP_PC_DISC_MOST_POP_IN", self:_pcLocalizeCategory(t:sub(17))) end
	if lc:sub(1, 11) == "popular in " then return _T(self, "TRMAPP_PC_DISC_POPULAR_IN", self:_pcLocalizeRegion("", t:sub(12))) end
	local n, yr = lc:match("^top (%d+) of (%d%d%d%d)$")
	if n then return _T(self, "TRMAPP_PC_DISC_TOP_OF", n, yr) end
	n = lc:match("^top (%d+)$"); if n then return _T(self, "TRMAPP_PC_DISC_TOP_N", n) end
	yr = lc:match("^best of (%d%d%d%d)$"); if yr then return _T(self, "TRMAPP_PC_DISC_BEST_OF", yr) end
	for _, p in ipairs({ { "loved by listeners of ", "TRMAPP_PC_DISC_LOVED_BY" }, { "because you like ", "TRMAPP_PC_DISC_BECAUSE" } }) do
		if lc:sub(1, #p[1]) == p[1] then local r = t:sub(#p[1] + 1):gsub("^%s+", ""); if r ~= "" then return _T(self, p[2], r) end end
	end
	return raw
end

function _openPocketDiscover(self, acc)
	local w, m = _pw(self, "text_list", _T(self, "TRMAPP_PC_DISCOVER_TITLE"), _pwait(self))
	local function load(regCode, saveReg)
		m:setItems(_pwait(self))
		local cmd = { "trm", "pc_discover", "lang:" .. _T(self, "TRMAPP_LANG_CODE") }
		if regCode and regCode ~= "" then _ins(cmd, "region:" .. regCode) end
		if saveReg then _ins(cmd, "save_region:1") end
		_pfetch(self, w, m, cmd, acc, function(d, items)
			local curReg = _s(d.region)
			local regName = self:_pcLocalizeRegion(curReg, d.region_name or curReg)
			for _, sec in ipairs(d.sections_loop or {}) do
				local rt = sec.title or sec.id or ""
				if sec.source_id and sec.source_id ~= "" and not _pcIsBareRec(rt) then
					local st = self:_pcLocalizeDiscoverTitle(rt)
					if not _pcIsBareRec(st) then _pa(items, st, function() self:_openPocketDiscoverList(sec.source_id, st, acc, curReg) end) end
				end
			end
			local cats, regs = d.categories_loop or {}, d.regions_loop or {}
			if #cats > 0 then _pa(items, _T(self, "TRMAPP_PC_CATEGORIES_MENU"), function() self:_openPocketDiscoverCategories(cats, acc, curReg) end) end
			if #regs > 0 then _pa(items, _T(self, "TRMAPP_PC_COUNTRY_ROW", regName), function() self:_openPocketRegionPicker(regs, curReg, function(nc) load(nc, true) end) end) end
		end)
	end
	load(nil, false)
	return w
end

function _openPocketDiscoverCategories(self, cats, acc, region)
	local items = {}
	for _, c in ipairs(cats or {}) do
		if c.source_id and c.source_id ~= "" then
			local n = self:_pcLocalizeCategory(c.name or "")
			_pa(items, n, function() self:_openPocketDiscoverList(c.source_id, n, acc, region) end)
		end
	end
	_pw(self, "text_list", _T(self, "TRMAPP_PC_CATEGORIES_TITLE"), items)
end

function _openPocketRegionPicker(self, regions, curReg, onPick)
	local items, w = {}
	for _, r in ipairs(regions or {}) do
		local code = _s(r.code)
		_pa(items, ((code == curReg) and "* " or "") .. self:_pcLocalizeRegion(code, r.name or code), function() w:hide(); if onPick then onPick(code) end end)
	end
	w = _pw(self, "text_list", _T(self, "TRMAPP_PC_COUNTRY_TITLE"), items)
end

function _openPocketDiscoverList(self, sourceId, title, acc, region)
	_ppaged(self, "play_list", self:_pcLocalizeDiscoverTitle(title or _T(self, "TRMAPP_PC_DISCOVER_TITLE")),
		function(off)
			local cmd = _pc({ "trm", "pc_discover_list", "source_id:" .. _s(sourceId), "offset:" .. off, "limit:" .. PC_BATCH, "lang:" .. _T(self, "TRMAPP_LANG_CODE") }, acc)
			if region and region ~= "" then _ins(cmd, "region:" .. region) end
			return cmd
		end,
		function(d, off, w) if off == 0 and d.title and d.title ~= "" then w:setTitle(self:_pcLocalizeDiscoverTitle(d.title)) end; return d.items_loop end,
		function(items, loaded, rebuild)
			for _, it in ipairs(loaded) do
				if it.item_type == "episode" then _pepr(self, items, it, _pcEpInfo(self, it, false), acc, { fromTab = "discover", onChanged = rebuild })
				else
					local sub = _s(it.author) .. (_b(it.subscribed) and ((_s(it.author) ~= "" and " · " or "") .. _T(self, "TRMAPP_PC_SUBSCRIBED")) or "")
					_ppod(self, items, it, sub, acc)
				end
			end
		end)
end

function _openPocketTab(self, tab, title, acc)
	_ppaged(self, "play_list", "Pocket Casts · " .. title,
		function(off) return _pc({ "trm", "pc_list", "tab:" .. tab, "offset:" .. off, "limit:" .. PC_BATCH }, acc) end,
		function(d) return d.items_loop end,
		function(items, loaded, _, reload)
			for _, it in ipairs(loaded) do
				if tab == "subs" then _ppod(self, items, it, it.author, acc)
				else _pepr(self, items, it, _pcEpInfo(self, it, true), acc, { fromTab = tab, onChanged = reload }) end
			end
		end,
		function(items, loaded, _, reload)
			if tab == "up_next" and #loaded > 0 and self._pcCanDel2 and (not self._pcLocked) then
				_pa(items, _T(self, "TRMAPP_PC_CLEAR_QUEUE_ROW"), function()
					_pconf(self, _T(self, "TRMAPP_PC_CLEAR_QUEUE_TITLE"), _T(self, "TRMAPP_PC_CLEAR_QUEUE_MSG"), _T(self, "TRMAPP_PC_CLEAR_QUEUE_CONFIRM"), function(cw)
						_pok(self, { "trm", "pc_upnext", "op:clear", "confirm:1" }, acc, "TRMAPP_PC_QUEUE_CLEARED", reload, cw)
					end)
				end)
			end
		end)
end

function _openPocketPlaylists(self, acc)
	local w, m = _pw(self, "text_list", _T(self, "TRMAPP_PC_FILTERS_MENU"), _pwait(self))
	_pfetch(self, w, m, { "trm", "pc_playlists" }, acc, function(d, items)
		for _, pl in ipairs(d.playlists_loop or d.items_loop or {}) do
			local t = _s(pl.title)
			_pa(items, t, function() self:_openPocketPlaylist(pl.uuid, t, acc) end)
		end
	end)
end

function _openPocketPlaylist(self, uuid, title, acc)
	local dlOnly, limited, scanned, totPods = false, false, 0, 0
	_ppaged(self, "play_list", _s(title or _T(self, "TRMAPP_PC_FILTERS_MENU")),
		function(off) return _pc({ "trm", "pc_playlists", "uuid:" .. _s(uuid), "offset:" .. off, "limit:" .. PC_BATCH }, acc) end,
		function(d, off, w)
			if off == 0 then
				if d.title and d.title ~= "" then w:setTitle(_s(d.title)) end
				dlOnly, limited = _b(d.download_only), _b(d.limited)
				scanned, totPods = tonumber(d.scanned_podcasts) or 0, tonumber(d.total_podcasts) or 0
			end
			return d.episodes_loop or d.items_loop
		end,
		function(items, loaded, _, reload)
			if dlOnly then _pa(items, _T(self, "TRM_PC_FILTER_DOWNLOADED_NOTE")) end
			if limited then _pa(items, _T(self, "TRM_PC_FILTER_LIMITED", scanned, totPods)) end
			for _, ep in ipairs(loaded) do _pepr(self, items, ep, _pcEpInfo(self, ep, true), acc, { fromTab = "playlist", onChanged = reload }) end
			if dlOnly and #loaded == 0 then return true end
		end)
end

function _openPocketFolders(self, acc)
	local w, m = _pw(self, "text_list", _T(self, "TRMAPP_PC_FOLDERS_MENU"), _pwait(self))
	local function load()
		m:setItems(_pwait(self))
		_pfetch(self, w, m, { "trm", "pc_folders" }, acc, function(d, items)
			for _, f in ipairs(d.folders_loop or {}) do
				local fn = _s(f.name)
				_pa(items, fn .. "\n" .. _T(self, "TRMAPP_PC_FOLDER_COUNT", tonumber(f.podcast_count) or 0), function() self:_openPocketFolder(f.uuid, fn, acc, load) end)
			end
			if not self._pcLocked then
				_pa(items, _T(self, "TRMAPP_PC_NEW_FOLDER"), function()
					_pinp(self, _T(self, "TRMAPP_PC_NEW_FOLDER_TITLE"), "", 1, function(name) _pfld(self, "create", { "name:" .. name }, acc, "TRMAPP_PC_FOLDER_CREATED", load) end)
				end)
			end
		end)
	end
	load()
end

function _openPocketFolder(self, fid, fname, acc, onParent)
	local curName, fkv = _s(fname or _T(self, "TRMAPP_PC_FOLDERS_MENU")), "folder_uuid:" .. _s(fid)
	local function notify() if onParent then onParent() end end
	_ppaged(self, "play_list", curName,
		function(off) return _pc({ "trm", "pc_folders", fkv, "offset:" .. off, "limit:" .. PC_BATCH }, acc) end,
		function(d, off, w)
			local dn = d.folder_name or d.name
			if off == 0 and dn and _s(dn) ~= "" then curName = _s(dn); w:setTitle(curName) end
			return d.podcasts_loop or d.items_loop
		end,
		function(items, loaded, _, reload)
			for _, p in ipairs(loaded) do
				local cm = (not self._pcLocked) and function()
					local ai, aw = {}
					_pa(ai, _T(self, "TRMAPP_PC_REMOVE_FROM_FOLDER"), function() _pfld(self, "move", { "podcast:" .. _s(p.uuid), "folder_uuid:" }, acc, "TRMAPP_PC_UPDATED", function() reload(); notify() end, aw) end)
					aw = _pw(self, "text_list", _s(p.title or _T(self, "TRMAPP_PODCAST")), ai)
				end or nil
				_ppod(self, items, p, p.author, acc, cm)
			end
		end,
		function(items, _, _, reload, w)
			if self._pcLocked then return end
			_pa(items, _T(self, "TRMAPP_PC_FOLDER_OPTS"), function()
				local oi, ow = {}
				_pa(oi, _T(self, "TRMAPP_PC_RENAME_FOLDER"), function()
					_pinp(self, _T(self, "TRMAPP_PC_RENAME_FOLDER"), curName, 1, function(nn)
						_pfld(self, "rename", { fkv, "name:" .. nn }, acc, "TRMAPP_PC_UPDATED", function() curName = nn; w:setTitle(nn); notify() end, ow)
					end)
				end)
				_pa(oi, _T(self, "TRMAPP_PC_ADD_POD_TO_FOLDER"), function()
					local pw, pm = _pw(self, "text_list", _T(self, "TRMAPP_PC_ADD_POD_TO_FOLDER"), { { text = _T(self, "TRMAPP_PC_LOADING") } })
					_pfetch(self, pw, pm, { "trm", "pc_list", "tab:subs", "offset:0", "limit:500" }, acc, function(d, pi)
						for _, p in ipairs(d.items_loop or {}) do
							_pa(pi, _s(p.title or _T(self, "TRMAPP_PODCAST")), function()
								_pfld(self, "move", { "podcast:" .. _s(p.uuid), fkv }, acc, "TRMAPP_PC_UPDATED", function() ow:hide(); reload(); notify() end, pw)
							end)
						end
					end)
				end)
				_pa(oi, _T(self, "TRMAPP_PC_DELETE_FOLDER"), function()
					_pconf(self, _T(self, "TRMAPP_PC_DEL_FOLDER_TITLE"), _T(self, "TRMAPP_PC_DEL_FOLDER_MSG", curName), _T(self, "TRMAPP_PC_DELETE_FOLDER"), function(cw)
						_pfld(self, "delete", { fkv, "confirm:1" }, acc, "TRMAPP_PC_FOLDER_DELETED", function() ow:hide(); w:hide(); notify() end, cw)
					end)
				end)
				ow = _pw(self, "text_list", curName, oi)
			end)
		end)
end

function _openPocketMoveToFolder(self, podUuid, acc)
	local w, m = _pw(self, "text_list", _T(self, "TRMAPP_PC_MOVE_TO_FOLDER"), { { text = _T(self, "TRMAPP_PC_LOADING") } })
	local function mv(tid) _pfld(self, "move", { "podcast:" .. _s(podUuid), "folder_uuid:" .. _s(tid) }, acc, "TRMAPP_PC_UPDATED", nil, w) end
	_pfetch(self, w, m, { "trm", "pc_folders" }, acc, function(d, items)
		_pa(items, _T(self, "TRMAPP_PC_NO_FOLDER"), function() mv("") end)
		for _, f in ipairs(d.folders_loop or {}) do _pa(items, _s(f.name), function() mv(f.uuid) end) end
	end)
end

function _openPocketPodcast(self, uuid, title, acc, opts)
	local sort, q, arch = (opts and opts.sort) or "newest", (opts and opts.q) or "", (opts and opts.include_archived) and true or false
	local pod, hasMeta = { uuid = _s(uuid), title = _s(title or _T(self, "TRMAPP_PODCAST")), author = "", description = "", subscribed = false }, false

	_ppaged(self, "play_list", pod.title,
		function(off)
			local cmd = _pc({ "trm", "pc_pod", "uuid:" .. _s(uuid), "offset:" .. off, "limit:" .. PC_BATCH, "sort:" .. _s(sort) }, acc)
			if q ~= "" then _ins(cmd, "q:" .. q) end
			if arch then _ins(cmd, "include_archived:1") end
			return cmd
		end,
		function(d, off, w)
			if off == 0 then
				hasMeta = (d.total_episodes ~= nil)
				if d.title and d.title ~= "" then pod.title = _s(d.title); w:setTitle(pod.title) end
				pod.author, pod.description, pod.subscribed = _s(d.author), _s(d.description), _b(d.subscribed)
			end
			local eps = d.episodes_loop or {}
			for _, ep in ipairs(eps) do
				if not ep.podcast_uuid or ep.podcast_uuid == "" then ep.podcast_uuid = pod.uuid end
				if not ep.podcast_title or ep.podcast_title == "" then ep.podcast_title = pod.title end
			end
			return eps, tonumber(d.total_episodes)
		end,
		function(items, loaded, rebuild, reload)
			if hasMeta and (not self._pcLocked) and (self._pcCanExplore or self._pcCanDel2) then
				if self._pcCanExplore then
					local sub = _T(self, pod.subscribed and "TRMAPP_PC_SUBSCRIBED" or "TRMAPP_PC_FOLLOW") .. (pod.author ~= "" and (" · " .. pod.author) or "")
					_pa(items, _T(self, "TRMAPP_PC_ABOUT_FOLLOW") .. "\n" .. sub, function() self:_openPocketPodcastInfo(pod, acc, function(ns) pod.subscribed = ns; rebuild() end) end)
				end
				local ss = _pcSortLabel(self, sort) .. (q ~= "" and (" · " .. q) or "") .. (arch and (" · " .. _T(self, "TRMAPP_PC_ARCHIVED_SHORT")) or "")
				_pa(items, _T(self, "TRMAPP_PC_SORT_SEARCH") .. "\n" .. ss, function()
					self:_openPocketSortSearchMenu(sort, q, arch, function(ns, nq, na) sort, q, arch = ns, nq, na and true or false; reload() end)
				end)
			end
			for _, ep in ipairs(loaded) do
				local pos, dur = tonumber(ep.pos) or 0, tonumber(ep.duration) or 0
				local sub = pos > 15 and _T(self, "TRMAPP_RESUME_OF", _fmtHMS(pos), _fmtHMS(dur)) or (_T(self, "TRMAPP_DURATION") .. " " .. _fmtHMS(dur))
				_pepr(self, items, ep, sub, acc, { podUuid = pod.uuid, podInfo = hasMeta and pod or nil, onSubChanged = function(ns) pod.subscribed = ns; rebuild() end, onChanged = reload })
			end
			if #loaded == 0 and q ~= "" then _pa(items, _T(self, "TRMAPP_SEARCH_NO_HITS", q) .. "\n" .. _T(self, "TRMAPP_SEARCH_TRY_ANOTHER")); return true end
		end, nil, function() return { { text = _T(self, "TRMAPP_LOADING_EPISODES") .. "\n" .. pod.title } } end, "TRMAPP_ERR_EPISODES")
end

function _openPocketPodcastInfo(self, pod, acc, onSubChanged)
	local desc = _pcCleanText(pod.description, 280)
	local hdr = ((pod.author and pod.author ~= "") and (pod.author .. "\n") or "") .. ((desc ~= "") and desc or _T(self, "TRMAPP_PC_NO_DESC"))
	local w, m = _pw(self, "text_list", _s(pod.title or _T(self, "TRMAPP_PODCAST")))
	m:setHeaderWidget(Textarea("help_text", hdr))

	local function rebuild()
		local items = {}
		local function setSub(v) pod.subscribed = v; if onSubChanged then onSubChanged(v) end; rebuild() end
		if self._pcCanExplore and (not self._pcLocked) then
			if pod.subscribed then
				if self._pcCanDel3 and self._pcHasPlus then _pa(items, _T(self, "TRMAPP_PC_MOVE_TO_FOLDER"), function() self:_openPocketMoveToFolder(pod.uuid, acc) end) end
				_pa(items, _T(self, "TRMAPP_PC_UNSUBSCRIBE"), function()
					_pconf(self, _T(self, "TRMAPP_PC_UNSUB_CONFIRM_TITLE"), _T(self, "TRMAPP_PC_UNSUB_CONFIRM_MSG", _s(pod.title or _T(self, "TRMAPP_PODCAST"))), _T(self, "TRMAPP_PC_UNSUBSCRIBE"), function(cw)
						_pok(self, { "trm", "pc_unsubscribe", "uuid:" .. _s(pod.uuid) }, acc, "TRMAPP_PC_UNSUBSCRIBED_TOAST", function() setSub(false) end, cw)
					end)
				end)
			else
				_pa(items, _T(self, "TRMAPP_PC_SUBSCRIBE"), function() _pok(self, { "trm", "pc_subscribe", "uuid:" .. _s(pod.uuid) }, acc, "TRMAPP_PC_SUBSCRIBED_TOAST", function() setSub(true) end) end)
			end
		end
		m:setItems(items)
	end

	rebuild()
	if self._pcCanDel3 and self._pcHasPlus == nil and pod.subscribed and not self._pcLocked then
		_pplus(self, w, acc, function(p) if p then rebuild() end end)
	end
end

function _openPocketSortSearchMenu(self, curSort, curQ, curArchived, onApply)
	local items, w = {}
	local function apply(s, q, a) w:hide(); if onApply then onApply(s, q, a) end end
	_pa(items, _T(self, "TRMAPP_PC_SEARCH_IN_POD"), function() w:hide(); _pinp(self, _T(self, "TRMAPP_PC_SEARCH_IN_POD"), curQ or "", 0, function(v) if onApply then onApply(curSort, v, curArchived) end end) end)
	if curQ and curQ ~= "" then _pa(items, _T(self, "TRMAPP_PC_CLEAR_SEARCH"), function() apply(curSort, "", curArchived) end) end
	if self._pcCanDel2 then _pa(items, _T(self, curArchived and "TRMAPP_PC_HIDE_ARCHIVED" or "TRMAPP_PC_SHOW_ARCHIVED"), function() apply(curSort, curQ, not curArchived) end) end
	for _, s in ipairs(PC_SORTS) do _pa(items, ((curSort == s[1]) and "* " or "") .. _T(self, s[2]), function() apply(s[1], curQ, curArchived) end) end
	w = _pw(self, "text_list", _T(self, "TRMAPP_PC_SORT_SEARCH"), items)
end

function _openPocketShowNotes(self, ep, acc)
	local w, ta = Window("text_list", _s(ep.title or _T(self, "TRMAPP_PC_SHOW_NOTES"))), Textarea("text", _T(self, "TRMAPP_PC_LOADING"))
	w._alive = true
	w:addListener(EVENT_WINDOW_POP, function() w._alive = false; ta:setValue(""); collectgarbage("step", 32); return EVENT_UNUSED end)
	w:addWidget(ta); self:tieAndShowWindow(w)
	_peinfo(self, ep, acc, function(d, err)
		if not w._alive then return end
		if err or not d then ta:setValue(_T(self, "TRMAPP_ERR_PREFIX", _s(err))); return end
		local txt = _pcCleanShowNotes(d.show_notes)
		ta:setValue((txt ~= "") and txt or _T(self, "TRMAPP_PC_NO_SHOW_NOTES"))
	end)
end

function _openPocketEpChapters(self, ep, acc)
	local w, m = _pw(self, "text_list", _T(self, "TRMAPP_BTN_CHAPTERS"), { { text = _T(self, "TRMAPP_PC_LOADING") } })
	_peinfo(self, ep, acc, function(d, err)
		if not w._alive then return end
		if err or not d then m:setItems({ { text = _T(self, "TRMAPP_ERR_PREFIX", _s(err)) } }); return end
		local items = {}
		for i, ch in ipairs(d.chapters_loop or {}) do
			local st, ct = math.max(0, math.floor(tonumber(ch.start) or 0)), _s(ch.title)
			if ct == "" then ct = _T(self, "TRMAPP_CHAPTER_NUM", i) end
			_pa(items, _fmtHMS(st) .. " " .. ct, function()
				w:hide()
				if self.sess.active and self.sess.source == "pocket" and self._pcLastPlayedUuid == _s(ep.uuid) then
					self:_rpc({ "trm", "seek", "pos:" .. st }, function() self:_toast(_T(self, "TRMAPP_TOAST_JUMPED_TO", _fmtHMS(st))); self:openNowPlaying() end, true)
				else self:_playPocketEp(ep, acc, st) end
			end)
		end
		if #items == 0 then _pa(items, _T(self, "TRMAPP_PC_NO_CHAPTERS")) end
		m:setItems(items)
	end)
end

function _openPocketEpActions(self, ep, acc, ctx)
	ctx = ctx or {}
	local w, m = _pw(self, "text_list", _T(self, "TRMAPP_PC_EP_ACTIONS"))

	local function runUpNext(op, extra)
		local cmd = { "trm", "pc_upnext", "op:" .. op, "uuid:" .. _s(ep.uuid) }
		for _, kv in ipairs(extra or {}) do _ins(cmd, kv) end
		_pok(self, cmd, acc, "TRMAPP_PC_QUEUE_UPDATED", ctx.onChanged, w)
	end

	local function runEpState(field, val)
		local cmd = { "trm", "pc_ep_state", "uuid:" .. _s(ep.uuid), "podcast:" .. _s(ep.podcast_uuid), field .. ":" .. val }
		local dur = tonumber(ep.duration) or 0
		if dur > 0 then _ins(cmd, "duration:" .. math.floor(dur)) end
		_pok(self, cmd, acc, "TRMAPP_PC_UPDATED", function(d)
			if d.status ~= nil then ep.status = tonumber(d.status) or ep.status elseif field == "played" then ep.status = (val == 1) and 3 or 1 end
			if d.starred ~= nil then ep.starred = tonumber(d.starred) or 0 elseif field == "starred" then ep.starred = val end
			if d.archived ~= nil then ep.archived = tonumber(d.archived) or 0 elseif field == "archived" then ep.archived = val end
			if ctx.onChanged then ctx.onChanged() end
		end, w)
	end

	local function rebuild()
		local items = {}
		local function go(fn) return function() w:hide(); fn() end end
		_pa(items, _T(self, "TRMAPP_BTN_PLAY"), go(function() self:_playPocketEp(ep, acc) end))
		if self._pcCanDel2 then
			_pa(items, _T(self, "TRMAPP_PC_SHOW_NOTES"), go(function() self:_openPocketShowNotes(ep, acc) end))
			_pa(items, _T(self, "TRMAPP_BTN_CHAPTERS"), go(function() self:_openPocketEpChapters(ep, acc) end))
		end
		if self._pcCanDel2 and (not self._pcLocked) then
			if ctx.fromTab == "up_next" then
				for _, a in ipairs({ { "TRMAPP_PC_MOVE_UP", "move", { "dir:up" } }, { "TRMAPP_PC_MOVE_DOWN", "move", { "dir:down" } }, { "TRMAPP_PC_MOVE_TOP", "move", { "dir:top" } }, { "TRMAPP_PC_REMOVE_UPNEXT", "remove" } }) do
					_pa(items, _T(self, a[1]), function() runUpNext(a[2], a[3]) end)
				end
			else
				local ex = {}
				for _, kv in ipairs({ { "podcast", ep.podcast_uuid }, { "title", ep.title }, { "url", ep.url }, { "published", ep.published } }) do
					if kv[2] and kv[2] ~= "" then _ins(ex, kv[1] .. ":" .. _s(kv[2])) end
				end
				_pa(items, _T(self, "TRMAPP_PC_PLAY_NEXT"), function() runUpNext("play_next", ex) end)
				_pa(items, _T(self, "TRMAPP_PC_PLAY_LAST"), function() runUpNext("play_last", ex) end)
			end
			for _, t in ipairs({
				{ tonumber(ep.status) == 3, "TRMAPP_PC_MARK_UNPLAYED", "TRMAPP_PC_MARK_PLAYED", "played" },
				{ _b(ep.starred), "TRMAPP_PC_UNSTAR", "TRMAPP_PC_STAR", "starred" },
				{ _b(ep.archived), "TRMAPP_PC_UNARCHIVE", "TRMAPP_PC_ARCHIVE", "archived" },
			}) do _pa(items, _T(self, t[1] and t[2] or t[3]), function() runEpState(t[4], t[1] and 0 or 1) end) end
		end
		if ctx.podInfo then _pa(items, _T(self, "TRMAPP_PC_ABOUT_PODCAST"), go(function() self:_openPocketPodcastInfo(ctx.podInfo, acc, ctx.onSubChanged) end))
		elseif ep.podcast_uuid and ep.podcast_uuid ~= "" and _s(ep.podcast_uuid) ~= _s(ctx.podUuid) then
			_pa(items, _T(self, "TRMAPP_PC_OPEN_PODCAST"), go(function() self:_openPocketPodcast(ep.podcast_uuid, ep.podcast_title, acc) end))
		end
		m:setItems(items)
	end

	rebuild()
	if self._pcCanDel2 and (not self._pcLocked) and ep.uuid and ep.uuid ~= ""
		and (ep.starred == nil or ep.archived == nil or ep.status == nil
			or ctx.fromTab == "up_next" or ctx.fromTab == "search" or ctx.fromTab == "discover") then
		_peinfo(self, ep, acc, function(d, err)
			if err or not d or not w._alive then return end
			for _, k in ipairs({ "starred", "archived", "status" }) do if d[k] ~= nil then ep[k] = tonumber(d[k]) end end
			for _, k in ipairs({ "title", "podcast_title" }) do if d[k] ~= nil and _s(d[k]) ~= "" then ep[k] = _s(d[k]) end end
			if d.duration ~= nil and (tonumber(d.duration) or 0) > 0 then ep.duration = tonumber(d.duration) end
			rebuild()
		end)
	end
end

function _playPocketEp(self, ep, acc, startPos)
	self:_toast(_T(self, "TRMAPP_STARTING", _s(ep.title or "episode")))
	local cmd = _pc({
		"trm", "pc_play", "uuid:" .. _s(ep.uuid), "podcast:" .. _s(ep.podcast_uuid),
		"title:" .. _s(ep.title or "Episode"), "pod_title:" .. _s(ep.podcast_title or "Pocket Casts"),
		"pos:" .. _s((startPos ~= nil) and startPos or (ep.pos or 0)), "duration:" .. _s(ep.duration or 0),
	}, acc)
	if startPos ~= nil then _ins(cmd, "start_pos:" .. _s(startPos)) end
	if ep.url and ep.url ~= "" then _ins(cmd, "url:" .. _s(ep.url)) end
	self:_rpc(cmd, function(_, err)
		if err then self:_toast(_T(self, "TRMAPP_ERR_PREFIX", _s(err)))
		else self._pcLastPlayedUuid = _s(ep.uuid); self.undoPos = nil; self:openNowPlaying() end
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
