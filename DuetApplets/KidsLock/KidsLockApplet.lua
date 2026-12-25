--[[ English overview: Squeezebox Duet Kids Lock (KidsLockApplet)
     Kid-safe Controller UI for Squeezebox Duet with a simplified home menu (Spotify, Now Playing,
     Sleep Timer), fixed speaker selection, volume cap, key lock, and a seek scale on the scroll
     wheel for long tracks. Everything goes through Lyrion. Texts are in strings.txt. --]]

local pairs, ipairs, tostring, tonumber, type, pcall = pairs, ipairs, tostring, tonumber, type, pcall

local oo        = require("loop.simple")
local math      = require("math")
local string    = require("string")
local table     = require("table")

local Applet    = require("jive.Applet")
local Framework = require("jive.ui.Framework")
local Window    = require("jive.ui.Window")
local Group     = require("jive.ui.Group")
local Icon      = require("jive.ui.Icon")
local Label     = require("jive.ui.Label")
local Popup     = require("jive.ui.Popup")
local Slider    = require("jive.ui.Slider")
local Canvas    = require("jive.ui.Canvas")
local Font      = require("jive.ui.Font")
local Surface   = require("jive.ui.Surface")
local Timer     = require("jive.ui.Timer")

local jnt           = jnt
local jiveMain      = jiveMain
local appletManager = appletManager

module(..., Framework.constants)
oo.class(_M, Applet)


-- The two allowed room speakers. Change lyrionName (or lyrionId, the player's MAC address)
-- to your own players; name is shown on the screen. lyrionId = nil matches by name only.
local ROOM_SPEAKERS = {
	skjerm = {
		key        = "skjerm",
		name       = "Kids' Room Display",
		lyrionId   = "02:00:00:00:00:01",
		lyrionName = "Kids' Room Display",
		menuId     = "kidsLockSpeakerSkjerm",
	},
	par = {
		key        = "par",
		name       = "Kids' Room Pair",
		lyrionId   = nil,
		lyrionName = "Kids' Room Pair",
		menuId     = "kidsLockSpeakerPar",
	},
}

local SPOTTY_WRAPPER_ID = "kidsLockSpotty"
local NOWPLAYING_ID     = "kidsLockNowPlaying"
local SLEEP_WRAPPER_ID  = "kidsLockSleep"

-- Spoleskala for lange spor (lydbøker). Hjulet i Spiller nå (eller hold ⏩/⏪)
-- åpner skalaen; hjulet flytter bare markøren, midtknappen spoler. Tilbake eller 8 s uten
-- handling avbryter. Gjelder bare spor som kan spoles og er minst 10 min.
local SEEK_MIN_DURATION = 600
local SEEK_IDLE_MS      = 8000
local SEEK_ACCEL_RESET  = 500   -- ms pause eller retningsskifte nullstiller farten
local SEEK_REPEAT_MS    = 200   -- holdt ⏩/⏪ inne i skalaen
local SEEK_END_MARGIN   = 5     -- spol aldri helt til slutten (da hopper Lyrion videre)

local ALLOWED_FIXED_IDS = {
	[SPOTTY_WRAPPER_ID]   = true,
	[NOWPLAYING_ID]       = true,
	[SLEEP_WRAPPER_ID]    = true,
	kidsLockSpeakerSkjerm = true,
	kidsLockSpeakerPar    = true,
}


function init(self)
	local s = self:getSettings()
	self.kidsMode = true         -- Default: Barnerom-modus ON
	self.keyLocked = false       -- Default: Tastelås OFF
	self.activeSource = "lyrion" -- alltid Lyrion

	local savedKey = s.activeSpeakerKey
	if savedKey ~= "skjerm" and savedKey ~= "par" then
		savedKey = "skjerm"
	end
	self.activeSpeakerKey = savedKey

	self.hiddenItems = {}
	self.spottyOrigItem = nil
	self.spottyWrapperItem = nil
	self.loggedSpotty = false
	self.loggedPlayersOnce = false

	self.homeKeyDown = false
	self.addHoldTimer = nil
	self.addHoldTriggered = false

	self.pauseHoldTimer = nil
	self.pauseHoldTriggered = false

	self.toastPopup = nil
	self.toastTimer = nil

	self.seek = nil              -- åpen spoleskala (tabell) eller nil

	-- Subscribe to Lyrion/SlimDiscovery notifications
	jnt:subscribe(self)

	if jiveMain and jiveMain.window then
		jiveMain.window:addListener(EVENT_WINDOW_ACTIVE, function()
			if self.kidsMode then
				self:applyHomeMenuFilter(false)
				self:enforceTargetLyrionPlayer()
			end
			return EVENT_UNUSED
		end)
	end

	if jiveMain and jiveMain.registerPostOnScreenInit then
		jiveMain:registerPostOnScreenInit(function()
			if self.kidsMode then
				self:applyHomeMenuFilter(true)
				self:enforceTargetLyrionPlayer()
			end
		end)
	end

	self.guardTicks = 0
	self.guardTimer = Timer(2000, function()
		if self.kidsMode then
			self:applyHomeMenuFilter(false)
			self:enforceTargetLyrionPlayer()
			self:enforceLyrionVolumeCap()
		end
		self.guardTicks = self.guardTicks + 1
		if self.guardTicks == 6 and not self.loggedSpotty and jiveMain then
			local ids = {}
			for id, it in pairs(jiveMain:getMenuTable() or {}) do
				table.insert(ids, tostring(id) .. "(" .. tostring(it.node) .. ":" .. tostring(it.text) .. ")")
			end
			log:warn("KidsLock: Spotty not found yet. MenuTable: ", table.concat(ids, ", "))
		end
		if self.guardTicks == 20 and self.guardTimer then
			self.guardTimer:setInterval(10000)
		end
	end)
	self.guardTimer:start()

	self.inputListener = Framework:addListener(
		EVENT_KEY_ALL | EVENT_SCROLL | EVENT_IR_ALL,
		function(event)
			return self:_onGlobalInput(event)
		end,
		-2
	)

	self:applyHomeMenuFilter(true)
end


--------------------------------------------------------------------------------
-- Public Services & Speaker Selection
--------------------------------------------------------------------------------

function _getActiveSpeaker(self)
	return ROOM_SPEAKERS[self.activeSpeakerKey] or ROOM_SPEAKERS.skjerm
end


function kidsLockIsKidsMode(self)
	return self.kidsMode
end


function kidsLockIsKeyLocked(self)
	return self.keyLocked
end


function kidsLockGetActiveSource(self)
	return self.activeSource
end


function kidsLockSetActiveSource(self, src)
	self.activeSource = "lyrion"   -- alt går via Lyrion
end


function kidsLockGetActiveSpeaker(self)
	local sp = self:_getActiveSpeaker()
	return sp.key, sp.name
end


function kidsLockSelectSpeaker(self, speakerKey)
	local target = ROOM_SPEAKERS[speakerKey]
	if not target then
		return
	end

	if self.activeSpeakerKey == speakerKey then
		self:_showToast(self:string("KIDSLOCK_PLAYING_ON", target.name), 1500)
		return
	end

	-- Pause active Lyrion player cleanly before switching
	local curLyrion = appletManager:callService("getCurrentPlayer")
	if curLyrion and curLyrion.getPlayMode and curLyrion:getPlayMode() == "play" then
		pcall(function() curLyrion:send({ "pause", 1 }) end)
	end

	self.activeSpeakerKey = speakerKey
	local s = self:getSettings()
	s.activeSpeakerKey = speakerKey
	pcall(function() self:storeSettings() end)

	-- Switch Lyrion player to matching room speaker
	self:enforceTargetLyrionPlayer()

	-- Refresh Home menu labels & title immediately
	self:applyHomeMenuFilter(true)
	Framework:playSound("WINDOWSHOW")
	self:_showToast(self:string("KIDSLOCK_SWITCHED_TO", target.name), 1800)
	log:warn("KidsLock: switched room speaker to ", target.name)
end


--------------------------------------------------------------------------------
-- Toast Helper
--------------------------------------------------------------------------------

function _showToast(self, text, durationMs)
	if self.toastTimer then
		self.toastTimer:stop()
		self.toastTimer = nil
	end
	if self.toastPopup then
		self.toastPopup:hide(Window.transitionNone)
		self.toastPopup = nil
	end

	local popup = Popup("toast_popup_text")
	popup:setAutoHide(false)
	popup:setAlwaysOnTop(true)
	popup:setAllowScreensaver(false)
	popup:addWidget(Group("group", {
		text = Label("text", tostring(text or "")),
	}))
	popup:show(Window.transitionFadeIn)
	self.toastPopup = popup

	local t = Timer(durationMs or 2000, function()
		if self.toastPopup == popup then
			popup:hide(Window.transitionFadeOut)
			self.toastPopup = nil
		end
		self.toastTimer = nil
	end, true)
	self.toastTimer = t
	t:start()
end


--------------------------------------------------------------------------------
-- Lyrion Player Lock (Active Room Speaker) & Volume Cap
--------------------------------------------------------------------------------

function _matchesSpeaker(player, sp)
	if not player then
		return false
	end
	if sp.lyrionId and player.getId then
		if string.lower(tostring(player:getId())) == string.lower(sp.lyrionId) then
			return true
		end
	end
	if sp.lyrionName and player.getName then
		local pname = string.lower(tostring(player:getName() or ""))
		if pname == string.lower(sp.lyrionName) then
			return true
		end
	end
	return false
end


function enforceTargetLyrionPlayer(self)
	if not self.kidsMode then
		return
	end
	local sp = self:_getActiveSpeaker()

	local cur = appletManager:callService("getCurrentPlayer")
	if _matchesSpeaker(cur, sp) then
		return
	end

	local ok, err = pcall(function()
		local availableNames = {}
		for id, player in appletManager:callService("iteratePlayers") do
			if player and player.getName then
				table.insert(availableNames, tostring(player:getName()) .. "(" .. tostring(player:getId()) .. ")")
			end
			if _matchesSpeaker(player, sp) then
				log:warn("KidsLock: locking Lyrion player to ", tostring(player:getName()), " (", tostring(player:getId()), ")")
				appletManager:callService("setCurrentPlayer", player)
				return
			end
		end
		if not self.loggedPlayersOnce and #availableNames > 0 then
			self.loggedPlayersOnce = true
			log:warn("KidsLock: Lyrion players seen: ", table.concat(availableNames, ", "))
		end
	end)
	if not ok then
		log:warn("KidsLock: iteratePlayers error: ", tostring(err))
	end
end


function enforceLyrionVolumeCap(self)
	if not self.kidsMode then
		return
	end
	local maxVol = self:_maxVolume()
	local player = appletManager:callService("getCurrentPlayer")
	if player and player.getVolume and player.volume then
		local vol = tonumber(player:getVolume())
		if vol and vol > maxVol then
			player:volume(maxVol, true)
		end
	end
end


function _maxVolume(self)
	local s = self:getSettings()
	return tonumber(s.maxVolume) or 75
end


function _adjustLyrionVolume(self, delta)
	local maxVol = self:_maxVolume()
	local player = appletManager:callService("getCurrentPlayer")
	if not player or not player.getVolume or not player.volume then
		return
	end
	local curVol = tonumber(player:getVolume()) or 20
	local newVol = math.floor(curVol + delta)
	local clamped = false
	if newVol < 0 then newVol = 0 end
	if newVol > maxVol then
		newVol = maxVol
		clamped = true
	end
	player:volume(newVol, true)
	if clamped then
		self:_showToast(self:string("KIDSLOCK_MAX_VOLUME", newVol), 1200)
	else
		self:_showToast(self:string("KIDSLOCK_VOLUME", newVol), 1000)
	end
end


--------------------------------------------------------------------------------
-- Spotty Discovery, Speaker Switch Items & Home Menu Filtering
--------------------------------------------------------------------------------

function _findSpottyItem(self)
	if not jiveMain then
		return nil
	end

	local menuTable = jiveMain:getMenuTable()
	if type(menuTable) ~= "table" then
		return nil
	end

	local best = nil
	for id, item in pairs(menuTable) do
		if type(item) == "table" and id ~= SPOTTY_WRAPPER_ID then
			local idL = string.lower(tostring(id or ""))
			local txtL = string.lower(tostring(item.text or ""))
			local nodeL = string.lower(tostring(item.node or ""))
			local isSpotty = (string.find(idL, "spotty") ~= nil) or (string.find(txtL, "spotty") ~= nil) or (txtL == "spotify")
			local isSettings = (string.find(nodeL, "setting") ~= nil) or (string.find(idL, "setting") ~= nil)
			if isSpotty and not isSettings and type(item.callback) == "function" then
				best = item
				if nodeL == "myapps" or nodeL == "home" then
					break
				end
			end
		end
	end

	if best then
		if best ~= self.spottyOrigItem then
			self.spottyOrigItem = best
			if not self.loggedSpotty then
				self.loggedSpotty = true
				log:warn("KidsLock: found Lyrion Spotty menu item id=", tostring(best.id), " text=", tostring(best.text), " node=", tostring(best.node))
			end
			self.spottyWrapperItem = {
				id        = SPOTTY_WRAPPER_ID,
				node      = "home",
				text      = "Spotify",
				icon      = best.icon or Icon("hm_myMusicPlaylists"),
				iconStyle = best.iconStyle or "hm_myMusicPlaylists",
				weight    = 1,
				noCustom  = 1,
				sound     = "WINDOWSHOW",
				callback  = function(event, menuItem)
					self:enforceTargetLyrionPlayer()
					self.activeSource = "lyrion"
					return best.callback(event, best)
				end,
			}
		end
		return self.spottyWrapperItem
	end

	return nil
end


function _buildNowPlayingItem(self)
	if not self.nowPlayingItem then
		self.nowPlayingItem = {
			id        = NOWPLAYING_ID,
			node      = "home",
			text      = self:string("KIDSLOCK_NOW_PLAYING"),
			icon      = Icon("hm_appletNowPlaying"),
			iconStyle = "hm_appletNowPlaying",
			weight    = 3,
			noCustom  = 1,
			sound     = "WINDOWSHOW",
			callback  = function()
				self:enforceTargetLyrionPlayer()
				appletManager:callService("goNowPlaying")
			end,
		}
	end
	return self.nowPlayingItem
end


function _findSleepItem(self)
	if not jiveMain then
		return nil
	end
	local it = jiveMain:getMenuItem("settingsSleep")
	if type(it) ~= "table" or type(it.callback) ~= "function" then
		return nil
	end
	if it ~= self.sleepOrigItem then
		self.sleepOrigItem = it
		self.sleepWrapperItem = {
			id        = SLEEP_WRAPPER_ID,
			node      = "home",
			text      = self:string("KIDSLOCK_SLEEP_TIMER"),
			icon      = Icon("hm_settingsSleep"),
			iconStyle = "hm_settingsSleep",
			weight    = 4,
			noCustom  = 1,
			sound     = "WINDOWSHOW",
			callback  = function(event, menuItem)
				self:enforceTargetLyrionPlayer()
				return it.callback(event, it)
			end,
		}
	end
	return self.sleepWrapperItem
end


function _getInactiveSpeaker(self)
	if self.activeSpeakerKey == "par" then
		return ROOM_SPEAKERS.skjerm
	end
	return ROOM_SPEAKERS.par
end


-- Nederst på hjemskjermen: bytt mellom de to høyttalerne på rommet (som før)
function _buildSwitchSpeakerItem(self)
	local other = self:_getInactiveSpeaker()
	return {
		id        = other.menuId,
		node      = "home",
		text      = self:string("KIDSLOCK_SWITCH_TO", other.name),
		icon      = Icon("hm_settingsAudio"),
		iconStyle = "hm_settingsAudio",
		weight    = 5,
		noCustom  = 1,
		sound     = "WINDOWSHOW",
		callback  = function()
			self:kidsLockSelectSpeaker(other.key)
		end,
	}
end


function _isAllowedHomeId(id)
	return ALLOWED_FIXED_IDS[id] or false
end


function applyHomeMenuFilter(self, forceRebuild)
	if not self.kidsMode then
		return
	end
	if not jiveMain or not jiveMain.nodeTable or not jiveMain.nodeTable["home"] then
		return
	end

	local homeNode = jiveMain.nodeTable["home"]
	local menu = homeNode.menu
	if not menu or not menu.items then
		return
	end

	-- Barnemenyen: Spotify, Spiller nå, Sovetimer (alt via Lyrion)
	local allowedOrder = {}
	local allowedById = {}
	local function add(item)
		if item then
			table.insert(allowedOrder, item.id)
			allowedById[item.id] = item
		end
	end
	add(self:_findSpottyItem())
	add(self:_buildNowPlayingItem())
	add(self:_findSleepItem())
	add(self:_buildSwitchSpeakerItem())

	local needsRebuild = (forceRebuild == true)
	local seenAllowed = {}
	local curIdx = 0

	for _, item in ipairs(menu.items) do
		if item and item.id and allowedById[item.id] and not seenAllowed[item.id] then
			seenAllowed[item.id] = true
			curIdx = curIdx + 1
			-- bytteknappen lages på nytt hver gang; den sammenlignes bare på id
			local isSwitch = (item.id == ROOM_SPEAKERS.skjerm.menuId or item.id == ROOM_SPEAKERS.par.menuId)
			if allowedOrder[curIdx] ~= item.id or (allowedById[item.id] ~= item and not isSwitch) then
				needsRebuild = true
			end
		else
			needsRebuild = true
			if item and item.id and not _isAllowedHomeId(item.id) and not self.hiddenItems[item.id] then
				self.hiddenItems[item.id] = jiveMain:getMenuItem(item.id) or item
			end
		end
	end

	if curIdx ~= #allowedOrder then
		needsRebuild = true
	end

	if not needsRebuild then
		return
	end

	if homeNode.items then
		for id, item in pairs(homeNode.items) do
			if not _isAllowedHomeId(id) then
				if not self.hiddenItems[id] then
					self.hiddenItems[id] = jiveMain:getMenuItem(id) or item
				end
				homeNode.items[id] = nil
			end
		end
	end

	local cleanItems = {}
	for _, id in ipairs(allowedOrder) do
		table.insert(cleanItems, allowedById[id])
	end

	local prevSel = menu:getSelectedIndex() or 1
	menu:setItems(cleanItems)
	if #cleanItems > 0 then
		if prevSel > #cleanItems then prevSel = 1 end
		menu:setSelectedIndex(prevSel)
	end
	jiveMain:setTitle(self:_getActiveSpeaker().name)
end


function restoreHomeMenu(self)
	if not jiveMain or not jiveMain.nodeTable or not jiveMain.nodeTable["home"] then
		return
	end

	jiveMain:setTitle(nil)
	local homeNode = jiveMain.nodeTable["home"]
	local menu = homeNode.menu
	if not menu then
		return
	end

	local kept = {}
	local existing = {}
	if menu.items then
		for _, item in ipairs(menu.items) do
			if item and item.id
				and not ALLOWED_FIXED_IDS[item.id] then
				table.insert(kept, item)
				existing[item.id] = true
			end
		end
	end
	menu:setItems(kept)

	for id, item in pairs(self.hiddenItems) do
		if item and not _isAllowedHomeId(id) and not existing[id] then
			local current = jiveMain:getMenuItem(id) or item
			homeNode.items[id] = current
			menu:addItem(current)
			existing[id] = true
		end
	end
	self.hiddenItems = {}
end


--------------------------------------------------------------------------------
-- SlimDiscovery / Player Notifications
--------------------------------------------------------------------------------

function notify_playerCurrent(self, player)
	if self.kidsMode then
		self:enforceTargetLyrionPlayer()
		self:applyHomeMenuFilter(false)
	end
end


function notify_playerModeChange(self, player, mode)
	if not self.kidsMode or not player then
		return
	end
	local sp = self:_getActiveSpeaker()
	if _matchesSpeaker(player, sp) then
		if mode == "play" then
			self.activeSource = "lyrion"
		end
	end
end


function notify_playerStatus(self, player)
	if self.kidsMode then
		self:enforceLyrionVolumeCap()
	end
end


function notify_serverConnected(self, server)
	if self.kidsMode then
		local t = Timer(1500, function()
			if self.kidsMode then
				self:enforceTargetLyrionPlayer()
				self:applyHomeMenuFilter(false)
			end
		end, true)
		t:start()
	end
end


--------------------------------------------------------------------------------
-- Mode Toggles
--------------------------------------------------------------------------------

function toggleKidsMode(self)
	pcall(self._seekClose, self, "modusbytte")
	self.kidsMode = not self.kidsMode

	if self.kidsMode then
		Framework:playSound("WINDOWSHOW")
		self:enforceTargetLyrionPlayer()
		self:applyHomeMenuFilter(true)
		jiveMain:closeToHome(true)
		self:_showToast(self:string("KIDSLOCK_KIDS_ON"), 2200)
		log:warn("KidsLock: Barnerom-modus aktivert")
	else
		self.keyLocked = false
		Framework:playSound("WINDOWHIDE")
		self:restoreHomeMenu()
		self:_showToast(self:string("KIDSLOCK_PARENT_ON"), 2200)
		log:warn("KidsLock: Foreldremodus aktivert")
	end
end


function toggleKeyLock(self)
	pcall(self._seekClose, self, "tastelås")
	self.keyLocked = not self.keyLocked

	if self.keyLocked then
		Framework:playSound("WINDOWSHOW")
		self:_showToast(self:string("KIDSLOCK_KEYLOCK_ON"), 2200)
		log:warn("KidsLock: Tastelås aktivert")
	else
		Framework:playSound("WINDOWHIDE")
		self:_showToast(self:string("KIDSLOCK_KEYLOCK_OFF"), 2000)
		log:warn("KidsLock: Tastelås deaktivert")
	end
end


function _cancelAddTimer(self)
	if self.addHoldTimer then
		self.addHoldTimer:stop()
		self.addHoldTimer = nil
	end
end


function _cancelPauseTimer(self)
	if self.pauseHoldTimer then
		self.pauseHoldTimer:stop()
		self.pauseHoldTimer = nil
	end
end


--------------------------------------------------------------------------------
-- Spoleskala for lange spor
--------------------------------------------------------------------------------

local function _fmtTime(sec)
	sec = math.floor(tonumber(sec) or 0)
	if sec < 0 then sec = 0 end
	local h = math.floor(sec / 3600)
	local m = math.floor((sec % 3600) / 60)
	local s = sec % 60
	if h > 0 then
		return string.format("%d:%02d:%02d", h, m, s)
	end
	return string.format("%d:%02d", m, s)
end


local function _onStack(win)
	if not win then
		return false
	end
	for _, w in ipairs(Framework.windowStack or {}) do
		if w == win then
			return true
		end
	end
	return false
end


-- Spilleren og sporets tid, bare hvis sporet kan spoles og er minst 10 min
function _seekPlayerInfo(self)
	local player = appletManager:callService("getCurrentPlayer")
	if not player or not player.isTrackSeekable or not player.getTrackElapsed then
		return nil
	end
	if not player:isTrackSeekable() then
		return nil
	end
	local elapsed, duration = player:getTrackElapsed()
	elapsed = tonumber(elapsed)
	duration = tonumber(duration)
	if not elapsed or not duration or duration < SEEK_MIN_DURATION then
		return nil
	end
	return player, elapsed, duration
end


function _seekIsOpen(self)
	local st = self.seek
	if not st then
		return false
	end
	if not _onStack(st.popup) then
		self:_seekClose("lukket utenfra")
		return false
	end
	return true
end


-- Hjulet åpner skalaen bare i barnemodus, med Spiller nå øverst og uten skjermsparer
function _seekWheelAllowed(self)
	if not self.kidsMode or self.keyLocked then
		return false
	end
	local stack = Framework.windowStack
	if not stack or not stack[1] then
		return false
	end
	local top = stack[1]
	if top == self.toastPopup and stack[2] then
		top = stack[2]
	end
	local np = appletManager:getAppletInstance("NowPlaying")
	if not np or not np.window or top ~= np.window then
		return false
	end
	if not self:_seekPlayerInfo() then
		return false
	end
	-- NB: ikke sjekk isScreensaverActive: når Spiller nå er skjermsparer (mens noe spiller)
	-- står flagget på helt til en ubrukt hendelse slukker det. Klokke/blank skjerm er
	-- allerede utelukket fordi Spiller nå må ligge øverst.
	return true
end


-- iPod-stil: én tynn linje fra start til slutt,
-- fylt fram til en ruter-markør, og måltiden rett over markøren. Ingen annen tekst.
local SEEK_FONT = nil

function _seekDraw(self, screen)
	local st = self.seek
	if not st then
		return
	end
	local px, py, pw, ph = 19, 126, 202, 68
	local x, y, w, h = st.popup:getBounds()
	if w and h and w > 60 and h > 40 then
		px, py, pw, ph = x, y, w, h
	end
	local x0 = px + 16
	local x1 = px + pw - 17
	local ly = py + ph - 22
	local frac = 0
	if st.duration and st.duration > 0 then
		frac = st.pos / st.duration
	end
	if frac < 0 then frac = 0 elseif frac > 1 then frac = 1 end
	local mx = math.floor(x0 + frac * (x1 - x0) + 0.5)

	-- linjen: lys fram til markøren, mørk resten
	screen:filledRectangle(x0, ly - 1, x1, ly + 1, 0x5A5A5AFF)
	if mx > x0 then
		screen:filledRectangle(x0, ly - 1, mx, ly + 1, 0xE7E7E7FF)
	end
	-- ruter-markør
	local r = 6
	screen:filledTrigon(mx - r, ly, mx, ly - r, mx + r, ly, 0xFFFFFFFF)
	screen:filledTrigon(mx - r, ly, mx, ly + r, mx + r, ly, 0xFFFFFFFF)

	-- måltiden over markøren
	if not SEEK_FONT then
		SEEK_FONT = Font:load("fonts/FreeSansBold.ttf", 18)
	end
	local txt = Surface:drawText(SEEK_FONT, 0xE7E7E7FF, _fmtTime(st.pos))
	local tw, th = txt:getSize()
	local tx = mx - math.floor(tw / 2)
	if tx < px + 8 then tx = px + 8 end
	if tx > px + pw - 8 - tw then tx = px + pw - 8 - tw end
	txt:blit(screen, tx, ly - r - 4 - th)
	txt:release()
end


function _seekRender(self)
	local st = self.seek
	if not st or not st.canvas then
		return
	end
	-- lerretet har ingen egen størrelse, så hele popupen må tegnes på nytt
	st.popup:reDraw()
	st.canvas:reDraw()
end


function _seekOpen(self, source)
	local player, elapsed, duration = self:_seekPlayerInfo()
	if not player then
		return false
	end
	self:_seekClose(nil)

	if self.toastTimer then
		self.toastTimer:stop()
		self.toastTimer = nil
	end
	if self.toastPopup then
		self.toastPopup:hide(Window.transitionNone)
		self.toastPopup = nil
	end

	local popup = Popup("scanner_popup")
	popup:setAutoHide(false)
	popup:setAlwaysOnTop(true)
	popup:setAllowScreensaver(false)
	popup.brieflyHandler = false

	local canvas = Canvas("debug_canvas", function(screen)
		local ok, err = pcall(self._seekDraw, self, screen)
		if not ok and self.seek then
			self:_seekFail(err)
		end
	end)
	popup:addWidget(canvas)
	popup:focusWidget(nil)

	local st = {
		popup      = popup,
		canvas     = canvas,
		player     = player,
		start      = elapsed,
		pos        = elapsed,
		duration   = duration,
		moved      = false,
		accelCount = 0,
		accelDir   = 0,
		lastTick   = 0,
		repeatDir  = nil,
	}
	st.idleTimer = Timer(SEEK_IDLE_MS, function()
		if self.seek == st then
			local ok, err = pcall(self._seekClose, self, "8 s uten handling")
			if not ok then self:_seekFail(err) end
		end
	end, true)
	st.repeatTimer = Timer(SEEK_REPEAT_MS, function()
		if self.seek == st and st.repeatDir then
			local ok, err = pcall(self._seekMove, self, st.repeatDir, 1)
			if not ok then self:_seekFail(err) end
		end
	end)
	-- følg avspillingen til hjulet er brukt
	st.liveTimer = Timer(1000, function()
		if self.seek == st and not st.moved then
			local ok, err = pcall(function()
				local e = tonumber((st.player:getTrackElapsed()))
				if e then
					st.start = e
					st.pos = e
					self:_seekRender()
				end
			end)
			if not ok then self:_seekFail(err) end
		end
	end)

	self.seek = st
	popup:show(Window.transitionNone)
	st.idleTimer:start()
	st.liveTimer:start()
	self:_seekRender()
	-- som fastvarens Scanner: slå av skjermsparer-flagget og start tidtakeren på nytt
	pcall(function()
		appletManager:callService("deactivateScreensaver")
		appletManager:callService("restartScreenSaverTimer")
	end)

	log:warn("KidsLock: spoleskala åpnet (", tostring(source), ") pos=", math.floor(elapsed), " lengde=", math.floor(duration))
	return true
end


function _seekMove(self, dir, n)
	local st = self.seek
	if not st then
		return
	end
	local now = Framework:getTicks()
	if dir ~= st.accelDir or (now - st.lastTick) > SEEK_ACCEL_RESET then
		st.accelCount = 0
	end
	st.accelDir = dir
	st.lastTick = now

	n = math.min(math.max(n or 1, 1), 5)
	for i = 1, n do
		st.accelCount = st.accelCount + 1
		local c = st.accelCount
		local step = 10
		if c > 35 then
			step = 300
		elseif c > 18 then
			step = 60
		elseif c > 8 then
			step = 30
		end
		st.pos = st.pos + dir * step
	end

	local maxPos = st.duration - SEEK_END_MARGIN
	if st.pos > maxPos then st.pos = maxPos end
	if st.pos < 0 then st.pos = 0 end

	st.moved = true
	st.idleTimer:restart()
	-- som fastvarens Scanner: slå av skjermsparer-flagget og start tidtakeren på nytt
	pcall(function()
		appletManager:callService("deactivateScreensaver")
		appletManager:callService("restartScreenSaverTimer")
	end)
	self:_seekRender()
end


function _seekClose(self, reason)
	local st = self.seek
	if not st then
		return
	end
	self.seek = nil
	st.idleTimer:stop()
	st.repeatTimer:stop()
	st.liveTimer:stop()
	if _onStack(st.popup) then
		st.popup:hide(Window.transitionNone)
	end
	if reason then
		log:warn("KidsLock: spoleskala lukket uten spoling (", reason, ")")
	end
end


function _seekConfirm(self)
	local st = self.seek
	if not st then
		return
	end
	local target = math.floor(st.pos)
	local player = st.player
	local moved = st.moved
	self:_seekClose(nil)

	if not moved then
		log:warn("KidsLock: spoleskala lukket, ingen endring")
		return
	end

	local ok, err = pcall(function() player:gototime(target) end)
	log:warn("KidsLock: spolet til ", target, ok and "" or (" FEIL " .. tostring(err)))
end


-- Taster mens skalaen er åpen. Returnerer EVENT_CONSUME, eller nil hvis tasten skal virke som før.
function _seekKey(self, keycode, etype)
	local st = self.seek
	if keycode == KEY_GO or keycode == KEY_RIGHT then
		if etype == EVENT_KEY_PRESS or etype == EVENT_KEY_HOLD then
			self:_seekConfirm()
		end
		return EVENT_CONSUME
	end
	if keycode == KEY_BACK or keycode == KEY_LEFT then
		if etype == EVENT_KEY_PRESS or etype == EVENT_KEY_HOLD then
			self:_seekClose("Tilbake")
		end
		return EVENT_CONSUME
	end
	if keycode == KEY_FWD or keycode == KEY_REW then
		local dir = (keycode == KEY_FWD) and 1 or -1
		if etype == EVENT_KEY_DOWN then
			self:_seekMove(dir, 1)
			st.repeatDir = dir
			st.repeatTimer:restart()
		elseif etype == EVENT_KEY_UP then
			st.repeatDir = nil
			st.repeatTimer:stop()
		end
		return EVENT_CONSUME
	end
	if etype == EVENT_KEY_DOWN or etype == EVENT_KEY_PRESS then
		self:_seekClose("annen tast")
	end
	return nil
end


-- Hjul (kalles i pcall). EVENT_CONSUME eller nil.
function _seekScroll(self, event)
	-- hjulet flytter bare markøren; første hakk åpner bare
	if self:_seekIsOpen() then
		local sc = event:getScroll() or 0
		if sc ~= 0 then
			self:_seekMove(sc > 0 and 1 or -1, math.abs(sc))
		end
		return EVENT_CONSUME
	end
	if self:_seekWheelAllowed() and self:_seekOpen("hjul") then
		return EVENT_CONSUME
	end
	return nil
end


-- Taster i barnemodus (kalles i pcall). EVENT_CONSUME eller nil.
function _seekKeyRoute(self, keycode, etype)
	-- skalaen åpen: midtknapp spoler, Tilbake avbryter, ⏩/⏪ flytter
	if self:_seekIsOpen() then
		return self:_seekKey(keycode, etype)
	end
	-- hold ⏩/⏪ på lange spor: samme skala, ingen automatisk hopp
	if (keycode == KEY_FWD or keycode == KEY_REW) and etype == EVENT_KEY_HOLD then
		if self:_seekOpen(keycode == KEY_FWD and "hold fwd" or "hold rew") then
			return EVENT_CONSUME
		end
	end
	return nil
end


-- Feil i spolekoden: lukk skalaen og la hjul/taster virke som før
function _seekFail(self, err)
	log:warn("KidsLock: spolefeil: ", tostring(err))
	local st = self.seek
	self.seek = nil
	if st then
		pcall(function() st.idleTimer:stop() end)
		pcall(function() st.repeatTimer:stop() end)
		pcall(function() st.liveTimer:stop() end)
		pcall(function()
			if _onStack(st.popup) then
				st.popup:hide(Window.transitionNone)
			end
		end)
	end
end


--------------------------------------------------------------------------------
-- Global Input Handling
--------------------------------------------------------------------------------

function _onGlobalInput(self, event)
	local etype = event:getType()
	local s = self:getSettings()
	local parentHoldMs = tonumber(s.parentHoldMs) or 5000
	local keyLockHoldMs = tonumber(s.keyLockHoldMs) or 3000
	local volStep = tonumber(s.volumeStep) or 5

	if etype == EVENT_SCROLL then
		if self.keyLocked then
			return EVENT_CONSUME
		end
		if self.kidsMode then
			-- Spoleskala; ved feil virker hjulet som før
			local ok, res = pcall(self._seekScroll, self, event)
			if not ok then
				self:_seekFail(res)
			elseif res then
				return res
			end
		end
		return EVENT_UNUSED
	end

	if (etype & EVENT_KEY_ALL) == 0 then
		if self.keyLocked then
			return EVENT_CONSUME
		end
		return EVENT_UNUSED
	end

	local keycode = event:getKeycode()

	-- Track KEY_HOME state so we NEVER interfere with Home + '+' (hard reset)
	if (keycode & KEY_HOME) ~= 0 then
		if etype == EVENT_KEY_DOWN then
			self.homeKeyDown = true
			self:_cancelAddTimer()
		elseif etype == EVENT_KEY_UP then
			self.homeKeyDown = false
		end
		if (keycode & KEY_ADD) ~= 0 then
			self:_cancelAddTimer()
			return EVENT_UNUSED
		end
	end

	-- 1) Parent Mode toggle: 5-second hold on KEY_ADD alone (never Home + '+')
	if keycode == KEY_ADD and not self.homeKeyDown then
		if etype == EVENT_KEY_DOWN then
			self.addHoldTriggered = false
			self:_cancelAddTimer()
			self.addHoldTimer = Timer(parentHoldMs, function()
				self.addHoldTimer = nil
				if not self.homeKeyDown then
					self.addHoldTriggered = true
					self:toggleKidsMode()
				end
			end, true)
			self.addHoldTimer:start()
			if self.kidsMode or self.keyLocked then
				return EVENT_CONSUME
			end
			return EVENT_UNUSED

		elseif etype == EVENT_KEY_UP then
			self:_cancelAddTimer()
			if self.addHoldTriggered or self.kidsMode or self.keyLocked then
				self.addHoldTriggered = false
				return EVENT_CONSUME
			end
			return EVENT_UNUSED

		elseif etype == EVENT_KEY_PRESS or etype == EVENT_KEY_HOLD then
			if self.addHoldTriggered or self.kidsMode or self.keyLocked then
				return EVENT_CONSUME
			end
			return EVENT_UNUSED
		end
	end

	-- 2) Night / Key Lock toggle: 3-second hold on KEY_PAUSE alone
	if keycode == KEY_PAUSE then
		if etype == EVENT_KEY_DOWN then
			self.pauseHoldTriggered = false
			self:_cancelPauseTimer()
			self.pauseHoldTimer = Timer(keyLockHoldMs, function()
				self.pauseHoldTimer = nil
				self.pauseHoldTriggered = true
				self:toggleKeyLock()
			end, true)
			self.pauseHoldTimer:start()
			if self.kidsMode or self.keyLocked then
				return EVENT_CONSUME
			end
			return EVENT_UNUSED

		elseif etype == EVENT_KEY_HOLD then
			return EVENT_CONSUME

		elseif etype == EVENT_KEY_PRESS then
			if self.pauseHoldTriggered or self.kidsMode or self.keyLocked then
				return EVENT_CONSUME
			end
			return EVENT_UNUSED

		elseif etype == EVENT_KEY_UP then
			self:_cancelPauseTimer()
			if self.pauseHoldTriggered then
				self.pauseHoldTriggered = false
				return EVENT_CONSUME
			end
			if self.kidsMode or self.keyLocked then
				local player = appletManager:callService("getCurrentPlayer")
				if player and player.togglePause then
					player:togglePause()
				end
				return EVENT_CONSUME
			end
			return EVENT_UNUSED
		end
	end

	-- 3) Volume Up / Down (allowed during Key Lock; capped by the maxVolume setting)
	if keycode == KEY_VOLUME_UP or keycode == KEY_VOLUME_DOWN then
		if self.kidsMode or self.keyLocked then
			if etype == EVENT_KEY_PRESS or etype == EVENT_KEY_HOLD then
				local delta = (keycode == KEY_VOLUME_UP) and volStep or (-volStep)
				self:_adjustLyrionVolume(delta)
			end
			return EVENT_CONSUME
		end
		return EVENT_UNUSED
	end

	-- 4) If Key Lock is ON: consume ALL other keys!
	if self.keyLocked then
		return EVENT_CONSUME
	end

	-- 5) Barnerom-modus key routing (alt via Lyrion)
	if self.kidsMode then
		-- Spoleskala; ved feil virker tastene som før
		local ok, res = pcall(self._seekKeyRoute, self, keycode, etype)
		if not ok then
			self:_seekFail(res)
		elseif res then
			return res
		end

		if keycode == (KEY_ADD | KEY_PLAY) then
			return EVENT_CONSUME
		end

		-- Short press on Home: toggle cleanly between Home menu and active Now Playing
		if keycode == KEY_HOME and etype == EVENT_KEY_PRESS then
			local stack = Framework.windowStack
			if stack and #stack == 1 then
				appletManager:callService("goNowPlaying")
			else
				Framework:playSound("JUMP")
				jiveMain:closeToHome(true)
			end
			return EVENT_CONSUME
		end
	end

	return EVENT_UNUSED
end
