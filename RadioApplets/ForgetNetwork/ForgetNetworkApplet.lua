--[[
ForgetNetworkApplet (v1.0.1)
Standalone SqueezePlay applet for Squeezebox Radio.
Lists all saved Wi-Fi networks and lets the user forget a single network
or all saved networks cleanly across:
  1. wpa_supplicant (/etc/wpa_supplicant.conf via REMOVE_NETWORK + SAVE_CONFIG)
  2. /etc/network/interfaces (removes auto eth1=<ssid> and iface <ssid> blocks)
  3. /etc/wifi-last (used by Custom Wi-Fi Package's wifi-unhold.sh)
--]]

local ipairs, pairs, pcall, tostring, type = ipairs, pairs, pcall, tostring, type

local io            = require("io")
local os            = require("os")
local string        = require("string")
local table         = require("table")

local oo            = require("loop.simple")
local Applet        = require("jive.Applet")
local System        = require("jive.System")
local Framework     = require("jive.ui.Framework")
local Group         = require("jive.ui.Group")
local Label         = require("jive.ui.Label")
local Popup         = require("jive.ui.Popup")
local SimpleMenu    = require("jive.ui.SimpleMenu")
local Task          = require("jive.ui.Task")
local Textarea      = require("jive.ui.Textarea")
local Timer         = require("jive.ui.Timer")
local Window        = require("jive.ui.Window")
local Networking    = require("jive.net.Networking")

local appletManager = appletManager
local jnt           = jnt

module(..., Framework.constants)
oo.class(_M, Applet)


local function _mungeSsid(ssid)
	return (string.gsub(tostring(ssid or ""), "[ \t]", "_"))
end


local function _shellDoubleQuoteEscape(str)
	local s = tostring(str or "")
	s = string.gsub(s, "\\", "\\\\")
	s = string.gsub(s, '"', '\\"')
	s = string.gsub(s, "%$", "\\$")
	s = string.gsub(s, "`", "\\`")
	return s
end


local function _readFile(path)
	local f = io.open(path, "r")
	if not f then
		return nil
	end
	local data = f:read("*a")
	f:close()
	return data
end


local function _trim(s)
	return (string.gsub(tostring(s or ""), "^%s*(.-)%s*$", "%1"))
end


function init(self)
	self.wlanIface = Networking:wirelessInterface(jnt)
end


function forgetNetworkMenu(self, menuItem)
	return self:openMenu(menuItem)
end


function openMenu(self, menuItem)
	local title = (menuItem and menuItem.text) or self:string("FORGET_NETWORK_TITLE")
	local window = Window("text_list", title, "settingstitle")
	window:setAllowScreensaver(false)

	local menu = SimpleMenu("menu")
	window:addWidget(menu)

	self.listWindow = window
	self.listMenu = menu

	self:tieAndShowWindow(window)
	self:_refreshList()
	return window
end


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


function _refreshList(self)
	Task("forgetNetworkList", self, function()
		local entries = self:_collectSavedNetworks()
		self:_populateListMenu(entries)
	end):addTask()
end


-- Runs inside a Task because Networking:request() asserts Task:running()
function _collectSavedNetworks(self)
	local byKey = {}
	local activeIfstate = nil
	local autoWifiMssid = nil

	if not self.wlanIface then
		self.wlanIface = Networking:wirelessInterface(jnt)
	end

	if self.wlanIface then
		local okState, cur = pcall(function() return self.wlanIface:_ifstate() end)
		if okState and type(cur) == "string" and cur ~= "" then
			activeIfstate = cur
		end
	end

	-- Check /etc/network/interfaces for auto eth1=<ssid> and saved wireless iface blocks
	local ifacesRaw = _readFile("/etc/network/interfaces")
	local ifaceSaved = {}
	if ifacesRaw then
		for line in string.gmatch(ifacesRaw .. "\n", "(.-)\n") do
			local autoMssid = string.match(line, "^auto%s+eth1=(%S+)")
			if autoMssid then
				autoWifiMssid = autoMssid
			end
			local ifaceName = string.match(line, "^iface%s+(%S+)%s+inet%s+")
			if ifaceName and ifaceName ~= "lo" and ifaceName ~= "eth0" and ifaceName ~= "eth1" then
				ifaceSaved[ifaceName] = true
			end
		end
	end

	-- Query wpa_supplicant LIST_NETWORKS (primary source)
	if self.wlanIface then
		local okList, listStr = pcall(function() return self.wlanIface:request("LIST_NETWORKS") end)
		if okList and type(listStr) == "string" then
			for nid, nssid, _, nflags in string.gmatch(listStr .. "\n", "([%d]+)\t([^\t\r\n]*)\t([^\t\r\n]*)\t([^\r\n]*)\n") do
				if nssid and nssid ~= "" then
					local mssid = _mungeSsid(nssid)
					local entry = byKey[mssid]
					if not entry then
						entry = {
							ssid = nssid,
							mssid = mssid,
							ids = {},
							isActive = false,
						}
						byKey[mssid] = entry
					end
					table.insert(entry.ids, nid)
					if nflags and string.find(nflags, "%[CURRENT%]") then
						entry.isActive = true
					end
				end
			end
		end
	end

	-- Include any orphan wireless iface blocks left in /etc/network/interfaces
	for mssid, _ in pairs(ifaceSaved) do
		if not byKey[mssid] then
			byKey[mssid] = {
				ssid = mssid,
				mssid = mssid,
				ids = {},
				isActive = false,
			}
		end
	end

	local entries = {}
	for _, entry in pairs(byKey) do
		if activeIfstate and (activeIfstate == entry.ssid or activeIfstate == entry.mssid) then
			entry.isActive = true
		elseif autoWifiMssid and autoWifiMssid == entry.mssid then
			-- Also treat auto eth1=<ssid> as active if eth1 is the configured auto interface
			entry.isActive = true
		end
		table.insert(entries, entry)
	end

	table.sort(entries, function(a, b)
		if a.isActive ~= b.isActive then
			return a.isActive
		end
		return string.lower(a.ssid) < string.lower(b.ssid)
	end)

	return entries
end


function _populateListMenu(self, entries)
	local menu = self.listMenu
	if not menu then
		return
	end

	local items = {}

	if #entries == 0 then
		menu:setHeaderWidget(Textarea("help_text", self:string("FORGET_NETWORK_NONE")))
		table.insert(items, {
			text = self:string("FORGET_NETWORK_CHOOSE_NEW"),
			sound = "WINDOWSHOW",
			callback = function()
				local ok = pcall(function() appletManager:callService("settingsNetworking") end)
				if not ok then
					pcall(function() appletManager:loadApplet("SetupNetworking"):settingsNetworking() end)
				end
			end,
		})
	else
		menu:setHeaderWidget(Textarea("help_text", self:string("FORGET_NETWORK_HELP")))

		for _, entry in ipairs(entries) do
			local e = entry
			local label = e.isActive
				and self:string("FORGET_NETWORK_ACTIVE", e.ssid)
				or e.ssid
			table.insert(items, {
				text = label,
				sound = "WINDOWSHOW",
				callback = function()
					self:_confirmForgetOne(e)
				end,
			})
		end

		table.insert(items, {
			text = self:string("FORGET_NETWORK_ALL"),
			sound = "WINDOWSHOW",
			callback = function()
				self:_confirmForgetAll(entries)
			end,
		})
	end

	menu:setItems(items)
	if #items > 0 then
		menu:setSelectedIndex(1)
	end
end


function _confirmForgetOne(self, entry)
	local window = Window("help_list", self:string("FORGET_NETWORK_CONFIRM_ONE_TITLE"), "settingstitle")
	window:setAllowScreensaver(false)

	local body = entry.isActive
		and self:string("FORGET_NETWORK_CONFIRM_ACTIVE_BODY", entry.ssid)
		or self:string("FORGET_NETWORK_CONFIRM_ONE_BODY", entry.ssid)

	local menu = SimpleMenu("menu", {
		{
			text = self:string("FORGET_NETWORK_CANCEL"),
			sound = "WINDOWHIDE",
			callback = function()
				window:hide()
			end,
		},
		{
			text = self:string("FORGET_NETWORK_ACTION_ONE"),
			sound = "WINDOWSHOW",
			callback = function()
				self:_runForget({ entry }, false, window)
			end,
		},
	})
	menu:setHeaderWidget(Textarea("help_text", body))
	menu:setSelectedIndex(1)

	window:addWidget(menu)
	self:tieAndShowWindow(window)
end


function _confirmForgetAll(self, entries)
	local window = Window("help_list", self:string("FORGET_NETWORK_CONFIRM_ALL_TITLE"), "settingstitle")
	window:setAllowScreensaver(false)

	local body = self:string("FORGET_NETWORK_CONFIRM_ALL_BODY", tostring(#entries))

	local menu = SimpleMenu("menu", {
		{
			text = self:string("FORGET_NETWORK_CANCEL"),
			sound = "WINDOWHIDE",
			callback = function()
				window:hide()
			end,
		},
		{
			text = self:string("FORGET_NETWORK_ACTION_ALL"),
			sound = "WINDOWSHOW",
			callback = function()
				self:_runForget(entries, true, window)
			end,
		},
	})
	menu:setHeaderWidget(Textarea("help_text", body))
	menu:setSelectedIndex(1)

	window:addWidget(menu)
	self:tieAndShowWindow(window)
end


function _bringDownWirelessIfNeeded(self, targets, removeAll)
	local activeIfstate = nil
	if self.wlanIface then
		local okState, cur = pcall(function() return self.wlanIface:_ifstate() end)
		if okState and type(cur) == "string" and cur ~= "" then
			activeIfstate = cur
		end
	end

	local shouldDisconnect = false
	if removeAll then
		shouldDisconnect = (activeIfstate ~= nil)
	else
		for _, entry in ipairs(targets) do
			if entry.isActive then
				shouldDisconnect = true
				break
			end
			if activeIfstate and (activeIfstate == entry.ssid or activeIfstate == entry.mssid) then
				shouldDisconnect = true
				break
			end
		end
	end

	if shouldDisconnect then
		if activeIfstate then
			local esc = _shellDoubleQuoteEscape(_mungeSsid(activeIfstate))
			os.execute('/sbin/ifdown "eth1=' .. esc .. '" -f >/dev/null 2>&1')
		else
			os.execute('/sbin/ifdown eth1 -f >/dev/null 2>&1')
		end

		local pidStr = _readFile("/var/run/udhcpc.eth1.pid")
		if pidStr then
			local pid = string.match(pidStr, "(%d+)")
			if pid then
				os.execute("kill -TERM " .. pid .. " >/dev/null 2>&1")
			end
		end

		if self.wlanIface then
			pcall(function() self.wlanIface:request("DISCONNECT") end)
		end
	end
end


function _cleanInterfacesFile(self, targetMssids, removeAll)
	local raw = _readFile("/etc/network/interfaces")
	if not raw then
		return
	end

	local out = {}
	local skipBlock = false

	for line in string.gmatch(raw .. "\n", "(.-)\n") do
		local isAuto = string.match(line, "^auto%s+") ~= nil
		local isMapping = string.match(line, "^mapping%s+") ~= nil
		local ifaceName = string.match(line, "^iface%s+(%S+)%s+")

		if isAuto then
			skipBlock = false
			local autoWifi = string.match(line, "^auto%s+eth1=(%S+)")
			if autoWifi and (removeAll or targetMssids[autoWifi]) then
				-- Drop auto eth1=<ssid> for forgotten wireless network(s)
			else
				table.insert(out, line)
			end
		elseif isMapping then
			skipBlock = false
			table.insert(out, line)
		elseif ifaceName then
			if ifaceName == "lo" or ifaceName == "eth0" or ifaceName == "eth1" then
				skipBlock = false
				table.insert(out, line)
			elseif removeAll or targetMssids[ifaceName] then
				skipBlock = true
			else
				skipBlock = false
				table.insert(out, line)
			end
		else
			if not skipBlock then
				table.insert(out, line)
			end
		end
	end

	local outStr = table.concat(out, "\n") .. "\n"
	-- Collapse excessive trailing blank lines while keeping file well-formed
	outStr = string.gsub(outStr, "\n\n\n+", "\n\n")
	System:atomicWrite("/etc/network/interfaces", outStr)
end


function _cleanWifiLast(self, targets, targetMssids, removeAll)
	local lastRaw = _readFile("/etc/wifi-last")
	if not lastRaw then
		return
	end
	if removeAll then
		os.remove("/etc/wifi-last")
		return
	end
	local lastVal = _trim(lastRaw)
	if lastVal == "" or targetMssids[lastVal] or targetMssids[_mungeSsid(lastVal)] then
		os.remove("/etc/wifi-last")
		return
	end
	for _, entry in ipairs(targets) do
		if lastVal == entry.ssid or lastVal == entry.mssid then
			os.remove("/etc/wifi-last")
			return
		end
	end
end


function _runForget(self, targets, removeAll, confirmWindow)
	Task("forgetNetworkRemove", self, function()
		if not self.wlanIface then
			self.wlanIface = Networking:wirelessInterface(jnt)
		end

		local targetMssids = {}
		local targetSsids = {}
		for _, entry in ipairs(targets) do
			targetMssids[entry.mssid] = true
			targetSsids[entry.ssid] = true
		end

		-- 1. Cleanly bring down eth1 if we are forgetting the active Wi-Fi network
		self:_bringDownWirelessIfNeeded(targets, removeAll)

		-- 2. Remove network(s) from wpa_supplicant and save config
		if self.wlanIface then
			local okList, listStr = pcall(function() return self.wlanIface:request("LIST_NETWORKS") end)
			if okList and type(listStr) == "string" then
				local removedAny = false
				for nid, nssid in string.gmatch(listStr .. "\n", "([%d]+)\t([^\t\r\n]*)\t") do
					local nm = _mungeSsid(nssid)
					if removeAll or targetSsids[nssid] or targetMssids[nm] then
						pcall(function() self.wlanIface:request("REMOVE_NETWORK " .. nid) end)
						removedAny = true
					end
				end
				if removedAny then
					pcall(function() self.wlanIface:request("SAVE_CONFIG") end)
				end
			end
		end

		-- 3. Remove iface and auto eth1=<ssid> entries from /etc/network/interfaces
		self:_cleanInterfacesFile(targetMssids, removeAll)

		-- 4. Clear /etc/wifi-last if it references a forgotten network
		self:_cleanWifiLast(targets, targetMssids, removeAll)

		-- 5. Flush to UBIFS flash
		os.execute("/bin/sync")

		-- 6. Clear cached network id in SetupNetworking scanResults if open underneath
		pcall(function()
			local sn = appletManager and appletManager.getAppletInstance and appletManager:getAppletInstance("SetupNetworking")
			if sn and type(sn.scanResults) == "table" then
				for ssid, entry in pairs(sn.scanResults) do
					local m = _mungeSsid(ssid)
					if removeAll or targetSsids[ssid] or targetMssids[m] then
						entry.id = nil
						entry.associated = false
						if entry.item then
							entry.item.style = "item"
							if sn.scanMenu then
								pcall(function() sn.scanMenu:updatedItem(entry.item) end)
							end
						end
					end
				end
			end
		end)

		if confirmWindow then
			confirmWindow:hide()
		end

		local updated = self:_collectSavedNetworks()
		self:_populateListMenu(updated)

		if removeAll then
			self:_showToast(self:string("FORGET_NETWORK_DONE_ALL"), 2200)
		elseif targets[1] then
			self:_showToast(self:string("FORGET_NETWORK_DONE_ONE", targets[1].ssid), 2200)
		end
	end):addTask()
end
