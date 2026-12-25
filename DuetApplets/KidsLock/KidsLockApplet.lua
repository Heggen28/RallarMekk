--[[ English overview: Squeezebox Duet Kids Lock (KidsLockApplet)
     Kid-safe Controller UI for Squeezebox Duet with simplified home menu, fixed speaker
     selection, and 2-stage audiobook precision seeking mapped to the scroll wheel.
     Optional auxiliary audiobook services (maKids*) are invoked via appletManager:callService
     only when such an applet is installed on the controller. --]]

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
local Timer     = require("jive.ui.Timer")

local jnt           = jnt
local jiveMain      = jiveMain
local appletManager = appletManager

module(..., Framework.constants)
oo.class(_M, Applet)


-- The two allowed room speakers for Kids' Room
local ROOM_SPEAKERS = {
	skjerm = {
		key        = "skjerm",
		name       = "Kids' Room Display",
		maPlayerId = "00000000-0000-0000-0000-000000000001",
		lyrionId   = "02:00:00:00:00:01",
		lyrionName = "Kids' Room Display",
		menuId     = "kidsLockSpeakerSkjerm",
	},
	par = {
		key        = "par",
		name       = "Kids' Room Pair",
		maPlayerId = "00000000-0000-0000-0000-000000000002",
		lyrionId   = nil, -- matched automatically by name in Lyrion
		lyrionName = "Kids' Room Pair",
		menuId     = "kidsLockSpeakerPar",
	},
}

local ALLOWED_FIXED_IDS = {
	maKidsStorytel   = true,
	maKidsNowPlaying = true,
	maKidsSleepTimer = true,
}

local SPOTTY_WRAPPER_ID = "kidsLockSpotty"


function init(self)
	local s = self:getSettings()
	self.kidsMode = true         -- Default: Barnerom-modus ON
	self.keyLocked = false       -- Default: Tastelås OFF
	self.activeSource = "lyrion" -- "lyrion" (Spotty) or "ma" (Storytel)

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

	-- Sync initial active speaker to MusicAssistantKids
	local sp = self:_getActiveSpeaker()
	appletManager:callService("maKidsSetTargetPlayer", sp.maPlayerId, sp.name)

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
	if src == "ma" or src == "lyrion" then
		self.activeSource = src
	end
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
		self:_showToast("Spiller på:\n" .. target.name, 1500)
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

	-- Switch Music Assistant target player (also stops old MA player)
	appletManager:callService("maKidsSetTargetPlayer", target.maPlayerId, target.name)

	-- Switch Lyrion player to matching room speaker
	self:enforceTargetLyrionPlayer()

	-- Refresh Home menu labels & title immediately
	self:applyHomeMenuFilter(true)
	Framework:playSound("WINDOWSHOW")
	self:_showToast("Byttet til:\n" .. target.name, 1800)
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
-- Lyrion Player Lock (Active Room Speaker) & 75% Volume Cap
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
	local s = self:getSettings()
	local maxVol = tonumber(s.maxVolume) or 75
	local player = appletManager:callService("getCurrentPlayer")
	if player and player.getVolume and player.volume then
		local vol = tonumber(player:getVolume())
		if vol and vol > maxVol then
			player:volume(maxVol, true)
		end
	end
end


function _adjustLyrionVolume(self, delta)
	local s = self:getSettings()
	local maxVol = tonumber(s.maxVolume) or 75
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
		self:_showToast("Maks volum: " .. tostring(newVol) .. "%", 1200)
	else
		self:_showToast("Volum: " .. tostring(newVol) .. "%", 1000)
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
			local isSpotty = (string.find(idL, "spotty") ~= nil) or (string.find(txtL, "spotty") ~= nil) or (txtL == "spotify" and id ~= "maKidsSpotify")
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
					if self.activeSource == "ma" then
						appletManager:callService("maKidsStop")
					end
					self.activeSource = "lyrion"
					return best.callback(event, best)
				end,
			}
		end
		return self.spottyWrapperItem
	end

	return nil
end


function _getInactiveSpeaker(self)
	if self.activeSpeakerKey == "par" then
		return ROOM_SPEAKERS.skjerm
	end
	return ROOM_SPEAKERS.par
end


function _buildSwitchSpeakerItem(self)
	local other = self:_getInactiveSpeaker()
	return {
		id        = other.menuId,
		node      = "home",
		text      = "Bytt til " .. other.name,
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
	return ALLOWED_FIXED_IDS[id]
		or id == SPOTTY_WRAPPER_ID
		or id == ROOM_SPEAKERS.skjerm.menuId
		or id == ROOM_SPEAKERS.par.menuId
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

	local spottyItem = self:_findSpottyItem()
	local switchItem = self:_buildSwitchSpeakerItem()

	local allowedOrder = {}
	if spottyItem then
		table.insert(allowedOrder, SPOTTY_WRAPPER_ID)
	end
	table.insert(allowedOrder, "maKidsStorytel")
	table.insert(allowedOrder, "maKidsNowPlaying")
	table.insert(allowedOrder, "maKidsSleepTimer")
	table.insert(allowedOrder, switchItem.id)

	local allowedById = {}
	if spottyItem then
		allowedById[SPOTTY_WRAPPER_ID] = spottyItem
	end
	allowedById[switchItem.id] = switchItem

	local needsRebuild = (forceRebuild == true)
	local seenAllowed = {}
	local curIdx = 0

	for _, item in ipairs(menu.items) do
		if item and item.id then
			if _isAllowedHomeId(item.id) then
				if seenAllowed[item.id] then
					needsRebuild = true
				else
					seenAllowed[item.id] = true
					curIdx = curIdx + 1
					if allowedOrder[curIdx] ~= item.id then
						needsRebuild = true
					end
					if item.id ~= SPOTTY_WRAPPER_ID
						and item.id ~= ROOM_SPEAKERS.skjerm.menuId
						and item.id ~= ROOM_SPEAKERS.par.menuId then
						allowedById[item.id] = item
					end
				end
			else
				needsRebuild = true
				if not self.hiddenItems[item.id] then
					self.hiddenItems[item.id] = jiveMain:getMenuItem(item.id) or item
				end
			end
		else
			needsRebuild = true
		end
	end

	if curIdx ~= #allowedOrder then
		needsRebuild = true
	end

	for _, id in ipairs(allowedOrder) do
		if not allowedById[id] then
			local fallback = (homeNode.items and homeNode.items[id]) or jiveMain:getMenuItem(id)
			if fallback then
				allowedById[id] = fallback
				needsRebuild = true
			end
		end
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
		if allowedById[id] then
			table.insert(cleanItems, allowedById[id])
		end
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
				and item.id ~= SPOTTY_WRAPPER_ID
				and item.id ~= ROOM_SPEAKERS.skjerm.menuId
				and item.id ~= ROOM_SPEAKERS.par.menuId then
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
			if self.activeSource == "ma" then
				appletManager:callService("maKidsStop")
			end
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
	self.kidsMode = not self.kidsMode

	if self.kidsMode then
		Framework:playSound("WINDOWSHOW")
		self:enforceTargetLyrionPlayer()
		self:applyHomeMenuFilter(true)
		jiveMain:closeToHome(true)
		self:_showToast("Barnerom-modus PÅ", 2200)
		log:warn("KidsLock: Barnerom-modus aktivert")
	else
		self.keyLocked = false
		Framework:playSound("WINDOWHIDE")
		self:restoreHomeMenu()
		self:_showToast("Foreldremodus PÅ", 2200)
		log:warn("KidsLock: Foreldremodus aktivert")
	end
end


function toggleKeyLock(self)
	self.keyLocked = not self.keyLocked

	if self.keyLocked then
		Framework:playSound("WINDOWSHOW")
		self:_showToast("Tastelås PÅ\n(Kun volum og pause)", 2200)
		log:warn("KidsLock: Tastelås aktivert")
	else
		Framework:playSound("WINDOWHIDE")
		self:_showToast("Tastelås AV", 2000)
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


function _isMusicAssistantControlling(self)
	if appletManager:callService("maKidsIsTopWindowOurs") then
		return true
	end
	return self.activeSource == "ma"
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
				if self:_isMusicAssistantControlling() then
					appletManager:callService("maKidsPlayPause")
				else
					local player = appletManager:callService("getCurrentPlayer")
					if player and player.togglePause then
						player:togglePause()   -- play/pause: pause() alone never resumes
					end
				end
				return EVENT_CONSUME
			end
			return EVENT_UNUSED
		end
	end

	-- 3) Volume Up / Down (allowed during Key Lock; capped at 75% on BOTH MA & Lyrion)
	if keycode == KEY_VOLUME_UP or keycode == KEY_VOLUME_DOWN then
		if self.kidsMode or self.keyLocked then
			if etype == EVENT_KEY_PRESS or etype == EVENT_KEY_HOLD then
				local delta = (keycode == KEY_VOLUME_UP) and volStep or (-volStep)
				if self:_isMusicAssistantControlling() then
					appletManager:callService("maKidsVolumeDelta", delta)
				else
					self:_adjustLyrionVolume(delta)
				end
			end
			return EVENT_CONSUME
		end
		return EVENT_UNUSED
	end

	-- 4) If Key Lock is ON: consume ALL other keys!
	if self.keyLocked then
		return EVENT_CONSUME
	end

	-- 5) Barnerom-modus key routing (Storytel -> MA, Spotty -> Lyrion)
	if self.kidsMode then
		if keycode == (KEY_ADD | KEY_PLAY) then
			return EVENT_CONSUME
		end

		local maControl = self:_isMusicAssistantControlling()

		if maControl then
			if keycode == KEY_PLAY then
				if etype == EVENT_KEY_PRESS then
					appletManager:callService("maKidsPlayFocused")
				end
				return EVENT_CONSUME
			end

			if keycode == KEY_FWD then
				if etype == EVENT_KEY_PRESS then
					appletManager:callService("maKidsNext")
				elseif etype == EVENT_KEY_HOLD then
					appletManager:callService("maKidsSeekRelative", 30)
				end
				return EVENT_CONSUME
			end

			if keycode == KEY_REW then
				if etype == EVENT_KEY_PRESS then
					appletManager:callService("maKidsPrev")
				elseif etype == EVENT_KEY_HOLD then
					appletManager:callService("maKidsSeekRelative", -30)
				end
				return EVENT_CONSUME
			end
		end

		-- Short press on Home: toggle cleanly between Home menu and active Now Playing
		if keycode == KEY_HOME and etype == EVENT_KEY_PRESS then
			local stack = Framework.windowStack
			if stack and #stack == 1 then
				if self.activeSource == "ma" then
					appletManager:callService("maKidsShowNowPlaying")
				else
					appletManager:callService("goNowPlaying")
				end
			else
				Framework:playSound("JUMP")
				jiveMain:closeToHome(true)
			end
			return EVENT_CONSUME
		end
	end

	return EVENT_UNUSED
end
