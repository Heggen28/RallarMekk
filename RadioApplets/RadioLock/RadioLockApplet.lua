--[[ English overview: Squeezebox Radio Lock (RadioLockApplet)
     Simplified travel/radio UI for Squeezebox Radio (baby): restricts the Home menu to
     NRK Radio, Radio Now Playing, Now Playing, and Wireless Networks (in front of the lock),
     removes Alarm and Sleep Timer, locks control to the local player, maps hardware presets
     1-6 locally without touching global Lyrion favorites, and toggles full menu via 5s hold on '+'. --]]

local ipairs, pairs, pcall, tonumber, tostring, type = ipairs, pairs, pcall, tonumber, tostring, type

local oo        = require("loop.simple")
local os        = require("os")
local table     = require("table")

local Applet    = require("jive.Applet")
local Framework = require("jive.ui.Framework")
local Group     = require("jive.ui.Group")
local Icon      = require("jive.ui.Icon")
local Label     = require("jive.ui.Label")
local Popup     = require("jive.ui.Popup")
local Timer     = require("jive.ui.Timer")
local Window    = require("jive.ui.Window")
local Player    = require("jive.slim.Player")
local datetime  = require("jive.utils.datetime")

local jnt           = jnt
local jiveMain      = jiveMain
local appletManager = appletManager

module(..., Framework.constants)
oo.class(_M, Applet)

local NRK_ID        = "radioLockNrk"
local RADIONOW_ID   = "radioLockRadioNow"
local NOWPLAYING_ID = "radioLockNowPlaying"
local WIFI_ID       = "radioLockWifi"

local ALLOWED_IDS = {
	[NRK_ID]        = true,
	[RADIONOW_ID]   = true,
	[NOWPLAYING_ID] = true,
	[WIFI_ID]       = true,
}

local DEFAULT_PRESETS = {
	[1] = { name = "NRK P1 Buskerud",    url = "trmnrk://live/p1_buskerud" },
	[2] = { name = "NRK P2",             url = "trmnrk://live/p2" },
	[3] = { name = "NRK Alltid Nyheter", url = "trmnrk://live/alltid_nyheter" },
	[4] = { name = "NRK Radio Super",    url = "trmnrk://live/radio_super" },
	[5] = { name = "Vinyl",              url = "https://live-bauerno.sharp-stream.com/vinyl_no_mp3" },
	[6] = { name = "Radio Rock",         url = "https://live-bauerno.sharp-stream.com/radiorock_no_mp3" },
}

local PRESET_KEYS = {
	[KEY_PRESET_1] = 1,
	[KEY_PRESET_2] = 2,
	[KEY_PRESET_3] = 3,
	[KEY_PRESET_4] = 4,
	[KEY_PRESET_5] = 5,
	[KEY_PRESET_6] = 6,
}

local BLOCKED_ACTIONS = {
	"go_alarms",
	"sleep",
	"go_favorites",
	"go_search",
	"go_music_library",
	"go_playlists",
	"go_playlist",
	"go_rhapsody",
	"go_settings",
	"create_mix",
	"add",
	"add_end",
	"play_next",
	"play_preset_0",
	"play_preset_7",
	"play_preset_8",
	"play_preset_9",
	"set_preset_0",
	"set_preset_1",
	"set_preset_2",
	"set_preset_3",
	"set_preset_4",
	"set_preset_5",
	"set_preset_6",
	"set_preset_7",
	"set_preset_8",
	"set_preset_9",
}


function init(self)
	self.locked = true
	self.hiddenItems = {}
	self.homeKeyDown = false
	self.addHoldTimer = nil
	self.addHoldTriggered = false
	self.toastPopup = nil
	self.toastTimer = nil

	jnt:subscribe(self)

	if jiveMain and jiveMain.window then
		jiveMain.window:addListener(EVENT_WINDOW_ACTIVE, function()
			if self.locked then
				self:applyHomeMenuFilter(false)
				self:enforceLocalPlayer()
			end
			return EVENT_UNUSED
		end)
	end

	if jiveMain and jiveMain.registerPostOnScreenInit then
		jiveMain:registerPostOnScreenInit(function()
			if self.locked then
				self:applyHomeMenuFilter(true)
				self:enforceLocalPlayer()
			end
		end)
	end

	self.guardTicks = 0
	self.guardTimer = Timer(2000, function()
		if self.locked then
			self:applyHomeMenuFilter(false)
			self:enforceLocalPlayer()
		end
		self.guardTicks = self.guardTicks + 1
		if self.guardTicks == 20 and self.guardTimer then
			self.guardTimer:setInterval(10000)
		end
	end)
	self.guardTimer:start()

	self.keyListener = Framework:addListener(EVENT_KEY_ALL, function(event)
		return self:_onGlobalKey(event)
	end, -2)

	self:_registerActionGuards()
	self:_enforce24hClock()
	self:applyHomeMenuFilter(true)
end


function _enforce24hClock(self)
	local s = self:getSettings()
	if s and s.use24hClock == false then
		return
	end
	pcall(function() datetime:setHours("24") end)
	pcall(function()
		local sdt = appletManager:loadApplet("SetupDateTime")
		if sdt and sdt.getSettings and sdt:getSettings()["hours"] ~= "24" then
			if sdt.setHours then
				sdt:setHours("24")
			else
				sdt:getSettings()["hours"] = "24"
			end
			sdt:storeSettings()
		end
	end)
end


function radioLockIsLocked(self)
	return self.locked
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

	local t = Timer(durationMs or 1800, function()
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
-- Local Player Lock
--------------------------------------------------------------------------------

function enforceLocalPlayer(self)
	if not self.locked then
		return
	end
	local lp = Player:getLocalPlayer()
	if not lp then
		return
	end
	local cur = appletManager:callService("getCurrentPlayer")
	if cur ~= lp then
		pcall(function() appletManager:callService("setCurrentPlayer", lp) end)
		pcall(function() Player:setCurrentPlayer(lp) end)
	end
end


--------------------------------------------------------------------------------
-- OPML Launchers & Presets 1-6
--------------------------------------------------------------------------------

function _openOpmlMenu(self, id, title, cmdName)
	self:enforceLocalPlayer()
	local lp = Player:getLocalPlayer()
	local srv = lp and lp:getSlimServer()
	if not srv or not srv:isConnected() then
		self:_showToast(self:string("RADIOLOCK_WAITING_SERVER"), 1800)
		return
	end
	local v = {
		id = id,
		text = tostring(title),
		actions = {
			go = {
				player = 0,
				cmd = { cmdName, "items" },
				params = { menu = cmdName },
			},
		},
	}
	-- Non-nil loadedCallback is required by SlimBrowser.browserActionRequest to push & show step.window
	local ok, err = pcall(function()
		appletManager:callService("browserActionRequest", nil, v, function() end)
	end)
	if not ok then
		log:error("RadioLock: browserActionRequest failed for ", tostring(cmdName), ": ", tostring(err))
	end
end


function _getPreset(self, idx)
	local s = self:getSettings()
	if s and type(s.presets) == "table" and s.presets[idx] then
		return s.presets[idx]
	end
	return DEFAULT_PRESETS[idx]
end


function _playPreset(self, idx)
	local p = self:_getPreset(idx)
	if not p or not p.url then
		return
	end
	self:enforceLocalPlayer()
	local lp = Player:getLocalPlayer()
	local srv = lp and lp:getSlimServer()
	if not srv or not srv:isConnected() then
		self:_showToast(self:string("RADIOLOCK_WAITING_SERVER"), 1800)
		return
	end
	Framework:playSound("PLAYBACK")
	srv:userRequest(function() end, lp:getId(), { "playlist", "play", p.url, p.name })
	self:_showToast(self:string("RADIOLOCK_PRESET_PLAYING", idx, p.name), 1600)
	pcall(function() appletManager:callService("goNowPlaying") end)
end


-- Pause CF 9.0.1 watch-arp.sh while switching Wi-Fi so it does not unload ar6000/wpa_supplicant mid-switch
function _pauseArpWatch(self, durationMs)
	if self.arpWatchTimer then
		self.arpWatchTimer:stop()
		self.arpWatchTimer = nil
	end
	os.execute("for p in $(pidof watch-arp.sh 2>/dev/null); do kill -STOP $p 2>/dev/null; done")
	self.arpWatchTimer = Timer(durationMs or 90000, function()
		self:_resumeArpWatch()
	end, true)
	self.arpWatchTimer:start()
end


function _resumeArpWatch(self)
	if self.arpWatchTimer then
		self.arpWatchTimer:stop()
		self.arpWatchTimer = nil
	end
	os.execute("for p in $(pidof watch-arp.sh 2>/dev/null); do kill -CONT $p 2>/dev/null; done")
end


--------------------------------------------------------------------------------
-- Home Menu Items & Filtering
--------------------------------------------------------------------------------

function _buildAllowedItems(self)
	if not self.nowPlayingItem then
		self.nowPlayingItem = {
			id        = NOWPLAYING_ID,
			node      = "home",
			text      = self:string("RADIOLOCK_NOW_PLAYING"),
			icon      = Icon("hm_appletNowPlaying"),
			iconStyle = "hm_appletNowPlaying",
			weight    = 1,
			noCustom  = 1,
			sound     = "WINDOWSHOW",
			callback  = function()
				self:enforceLocalPlayer()
				appletManager:callService("goNowPlaying")
			end,
		}
	end
	if not self.nrkItem then
		self.nrkItem = {
			id        = NRK_ID,
			node      = "home",
			text      = self:string("RADIOLOCK_NRK"),
			icon      = Icon("hm_myApps"),
			iconStyle = "hm_myApps",
			weight    = 2,
			noCustom  = 1,
			sound     = "WINDOWSHOW",
			callback  = function()
				self:_openOpmlMenu("opmltrmnrkradio", self:string("RADIOLOCK_NRK"), "trmnrkradio")
			end,
		}
	end
	if not self.radioNowItem then
		self.radioNowItem = {
			id        = RADIONOW_ID,
			node      = "home",
			text      = self:string("RADIOLOCK_RADIONOW"),
			icon      = Icon("hm_radio"),
			iconStyle = "hm_radio",
			weight    = 3,
			noCustom  = 1,
			sound     = "WINDOWSHOW",
			callback  = function()
				self:_openOpmlMenu("opmlradionowplaying", self:string("RADIOLOCK_RADIONOW"), "radionowplaying")
			end,
		}
	end
	if not self.wifiItem then
		self.wifiItem = {
			id        = WIFI_ID,
			node      = "home",
			text      = self:string("RADIOLOCK_WIFI"),
			icon      = Icon("hm_settings"),
			iconStyle = "hm_settings",
			weight    = 4,
			noCustom  = 1,
			sound     = "WINDOWSHOW",
			callback  = function()
				-- Pause watch-arp.sh before SetupNetworking brings eth1 down during SSID switching
				self:_pauseArpWatch(90000)
				-- Open wireless/network selection directly without exposing networkSettings/appletRemoteSlimservers
				local ok = pcall(function() appletManager:callService("settingsNetworking") end)
				if not ok then
					pcall(function() appletManager:loadApplet("SetupNetworking"):settingsNetworking() end)
				end
			end,
		}
	end
	return { self.nowPlayingItem, self.nrkItem, self.radioNowItem, self.wifiItem }
end


function applyHomeMenuFilter(self, forceRebuild)
	if not self.locked then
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

	local allowedList = self:_buildAllowedItems()
	local allowedOrder = {}
	local allowedById = {}
	for _, it in ipairs(allowedList) do
		table.insert(allowedOrder, it.id)
		allowedById[it.id] = it
	end

	local needsRebuild = (forceRebuild == true)
	local seenAllowed = {}
	local curIdx = 0

	for _, item in ipairs(menu.items) do
		if item and item.id and allowedById[item.id] and not seenAllowed[item.id] then
			seenAllowed[item.id] = true
			curIdx = curIdx + 1
			if allowedOrder[curIdx] ~= item.id or allowedById[item.id] ~= item then
				needsRebuild = true
			end
		else
			needsRebuild = true
			if item and item.id and not ALLOWED_IDS[item.id] and not self.hiddenItems[item.id] then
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
			if not ALLOWED_IDS[id] then
				if not self.hiddenItems[id] then
					self.hiddenItems[id] = jiveMain:getMenuItem(id) or item
				end
				homeNode.items[id] = nil
			end
		end
	end

	local prevSel = menu:getSelectedIndex() or 1
	menu:setItems(allowedList)
	if #allowedList > 0 then
		if prevSel > #allowedList then prevSel = 1 end
		menu:setSelectedIndex(prevSel)
	end
end


function restoreHomeMenu(self)
	if not jiveMain or not jiveMain.nodeTable or not jiveMain.nodeTable["home"] then
		return
	end

	local homeNode = jiveMain.nodeTable["home"]
	local menu = homeNode.menu
	if not menu then
		return
	end

	local kept = {}
	local existing = {}
	if menu.items then
		for _, item in ipairs(menu.items) do
			if item and item.id and not ALLOWED_IDS[item.id] then
				table.insert(kept, item)
				existing[item.id] = true
			end
		end
	end
	menu:setItems(kept)

	for id, item in pairs(self.hiddenItems) do
		if item and not ALLOWED_IDS[id] and not existing[id] then
			local current = jiveMain:getMenuItem(id) or item
			homeNode.items[id] = current
			menu:addItem(current)
			existing[id] = true
		end
	end
	self.hiddenItems = {}
end


--------------------------------------------------------------------------------
-- Notifications & Lock Toggle
--------------------------------------------------------------------------------

function notify_playerCurrent(self, player)
	if self.locked then
		self:enforceLocalPlayer()
		self:applyHomeMenuFilter(false)
	end
end


function notify_networkConnected(self)
	-- Resume watch-arp.sh 10s after the new Wi-Fi connection settles and populates /proc/net/arp
	if self.arpWatchTimer then
		self:_pauseArpWatch(10000)
	end
end


function notify_serverConnected(self, server)
	if self.locked then
		Timer(1500, function()
			if self.locked then
				self:enforceLocalPlayer()
				self:applyHomeMenuFilter(false)
			end
		end, true):start()
	end
end


function toggleLock(self)
	self.locked = not self.locked
	if self.locked then
		Framework:playSound("WINDOWSHOW")
		self:enforceLocalPlayer()
		self:applyHomeMenuFilter(true)
		jiveMain:closeToHome(true)
		self:_showToast(self:string("RADIOLOCK_LOCKED_ON"), 2000)
		log:warn("RadioLock: locked mode enabled")
	else
		Framework:playSound("WINDOWHIDE")
		self:restoreHomeMenu()
		self:_showToast(self:string("RADIOLOCK_UNLOCKED_ON"), 2000)
		log:warn("RadioLock: full menu enabled")
	end
end


function _cancelAddTimer(self)
	if self.addHoldTimer then
		self.addHoldTimer:stop()
		self.addHoldTimer = nil
	end
end


--------------------------------------------------------------------------------
-- Global Action & Key Guards
--------------------------------------------------------------------------------

function _registerActionGuards(self)
	for idx = 1, 6 do
		local n = idx
		pcall(function()
			Framework:addActionListener("play_preset_" .. tostring(n), self, function(s)
				if s.locked then
					s:_playPreset(n)
					return EVENT_CONSUME
				end
				return EVENT_UNUSED
			end, -2)
		end)
	end

	for _, act in ipairs(BLOCKED_ACTIONS) do
		pcall(function()
			Framework:addActionListener(act, self, function(s)
				if s.locked then
					return EVENT_CONSUME
				end
				return EVENT_UNUSED
			end, -2)
		end)
	end
end


function _onGlobalKey(self, event)
	local etype = event:getType()
	local keycode = event:getKeycode()
	local s = self:getSettings()
	local unlockHoldMs = tonumber(s and s.unlockHoldMs) or 5000

	-- Track KEY_HOME state so we NEVER interfere with Home + '+' (hard reset combo)
	if keycode == KEY_HOME then
		if etype == EVENT_KEY_DOWN then
			self.homeKeyDown = true
			self:_cancelAddTimer()
		elseif etype == EVENT_KEY_UP then
			self.homeKeyDown = false
		end
	elseif keycode == (KEY_HOME + KEY_ADD) then
		self:_cancelAddTimer()
		return EVENT_UNUSED
	end

	-- 1) Toggle locked/full mode via 5-second hold on KEY_ADD alone
	if keycode == KEY_ADD and not self.homeKeyDown then
		if etype == EVENT_KEY_DOWN then
			self.addHoldTriggered = false
			self:_cancelAddTimer()
			self.addHoldTimer = Timer(unlockHoldMs, function()
				self.addHoldTimer = nil
				if not self.homeKeyDown then
					self.addHoldTriggered = true
					self:toggleLock()
				end
			end, true)
			self.addHoldTimer:start()
			return self.locked and EVENT_CONSUME or EVENT_UNUSED
		elseif etype == EVENT_KEY_UP then
			self:_cancelAddTimer()
			if self.addHoldTriggered or self.locked then
				self.addHoldTriggered = false
				return EVENT_CONSUME
			end
			return EVENT_UNUSED
		elseif etype == EVENT_KEY_PRESS or etype == EVENT_KEY_HOLD then
			if self.addHoldTriggered or self.locked then
				return EVENT_CONSUME
			end
			return EVENT_UNUSED
		end
	end

	if not self.locked then
		return EVENT_UNUSED
	end

	-- 2) Block hardware Alarm button completely in locked mode
	if keycode == KEY_ALARM then
		return EVENT_CONSUME
	end

	-- 3) Hardware Presets 1-6: short press plays fixed preset, hold is blocked
	local presetIdx = PRESET_KEYS[keycode]
	if presetIdx then
		if etype == EVENT_KEY_PRESS then
			self:_playPreset(presetIdx)
		elseif etype == EVENT_KEY_HOLD then
			self:_showToast(self:string("RADIOLOCK_PRESET_LOCKED"), 1500)
		end
		return EVENT_CONSUME
	end

	-- 4) Short press on Home toggles cleanly between Home menu and Now Playing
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

	return EVENT_UNUSED
end
