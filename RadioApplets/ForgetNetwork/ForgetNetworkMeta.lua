--[[
ForgetNetworkMeta (v1.0.1)
Adds "Forget Network" / "Glem nettverk" under Settings -> Advanced -> Networking
and directly inside the Wireless Networks scan menu (SetupNetworking) so saved
Wi-Fi networks can be removed without a factory reset or unlocking RadioLock.
--]]

local getfenv, pcall, tostring, type = getfenv, pcall, tostring, type

local oo            = require("loop.simple")
local AppletMeta    = require("jive.AppletMeta")

local appletManager = appletManager
local jiveMain      = jiveMain

module(...)
oo.class(_M, AppletMeta)


function jiveVersion(meta)
	return 1, 1
end


function registerApplet(meta)
	meta:registerService("forgetNetworkMenu")

	jiveMain:addItem(meta:menuItem(
		'appletForgetNetwork',
		'networkSettings',
		'FORGET_NETWORK_TITLE',
		function(applet, ...) applet:openMenu(...) end,
		3
	))
end


function configureApplet(meta)
	local fnTitle = tostring(meta:string("FORGET_NETWORK_TITLE"))

	local function _hookSetupNetworking(snObj)
		if not snObj or type(snObj.settingsNetworking) ~= "function" then
			return
		end
		local snMod = getfenv(snObj.settingsNetworking)
		if type(snMod) ~= "table" or type(snMod._networkScanComplete) ~= "function" then
			return
		end
		if snMod._forgetNetworkWrapped then
			return
		end
		snMod._forgetNetworkWrapped = true

		local origScanComplete = snMod._networkScanComplete
		snMod._networkScanComplete = function(snSelf, iface, ...)
			local res = origScanComplete(snSelf, iface, ...)
			pcall(function()
				if snSelf and snSelf.scanMenu then
					snSelf.scanMenu:addItem({
						text = fnTitle,
						sound = "WINDOWSHOW",
						callback = function()
							local ok = pcall(function() appletManager:callService("forgetNetworkMenu") end)
							if not ok then
								pcall(function() appletManager:loadApplet("ForgetNetwork"):openMenu() end)
							end
						end,
						weight = 13,
					})
				end
			end)
			return res
		end
	end

	if appletManager and not appletManager._forgetNetworkLoadHooked then
		appletManager._forgetNetworkLoadHooked = true
		local origLoadApplet = appletManager.loadApplet
		appletManager.loadApplet = function(mgr, appletName, ...)
			local obj = origLoadApplet(mgr, appletName, ...)
			if appletName == "SetupNetworking" and obj then
				pcall(_hookSetupNetworking, obj)
			end
			return obj
		end
	end

	if appletManager and appletManager.getAppletInstance then
		pcall(_hookSetupNetworking, appletManager:getAppletInstance("SetupNetworking"))
	end
end
