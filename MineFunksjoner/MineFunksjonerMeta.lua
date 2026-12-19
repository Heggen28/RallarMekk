local oo            = require("loop.simple")
local AppletMeta    = require("jive.AppletMeta")
local SimpleMenu    = require("jive.ui.SimpleMenu")
local Textarea      = require("jive.ui.Textarea")
local Timer         = require("jive.ui.Timer")
local Window        = require("jive.ui.Window")
local lfs           = require("lfs")
local Comet         = require("jive.net.Comet")
local log           = require("jive.utils.log").logger("applet.MineFunksjoner")

local os, package, pcall, tostring = os, package, pcall, tostring
local appletManager = appletManager
local jiveMain      = jiveMain

module(...)
oo.class(_M, AppletMeta)

function jiveVersion(meta)
	return 1, 1
end

function defaultSettings(meta)
	return {}
end

-- øverst under Innstillinger
function registerApplet(meta)
	jiveMain:addItem(meta:menuItem('mineFunksjoner', 'settings', 'MINEFUNK_TITLE',
		function(applet, ...) applet:openMenu(...) end, 1))
end

-- Roon svarer ikke på frakobling slik Lyrion gjør. Forbindelsen blir da stående i UNCONNECTING, og neste
-- spørring til alle servere (Applet-installasjon) stopper i en assert i Comet._reconnect.
-- Regn den som frakoblet i stedet, som om svaret hadde kommet.
local function _tettRoonFeil()
	if Comet.rallarmekkVakt then return end
	local original = Comet.request
	Comet.rallarmekkVakt = true
	Comet.request = function(self, ...)
		if self.state == "UNCONNECTING" then
			self.clientId = nil
			self.state = "UNCONNECTED"
		end
		return original(self, ...)
	end
end

-- Er RallarMekk-pakken fjernet i Applet-installasjon, ligger appletene den la inn igjen.
-- Da spør vi om de også skal bort. Gjelder bare Touch-er der pakken la dem inn (merkefila finnes).
-- Feiler en oppdatering, finnes pakkemappen fortsatt, og da spør vi ikke.
local MERKE = "/etc/squeezeplay/rallarmekk-fra-installasjon"

local function _appletsMappe()
	for dir in package.path:gmatch("([^;]*)%?[^;]*;") do
		local d = dir .. "applets"
		if lfs.attributes(d .. "/MineFunksjoner/fjern.sh", "mode") == "file" then return d end
	end
end

local function _fjernAlt(mappe)
	os.execute("cp '" .. mappe .. "/MineFunksjoner/fjern.sh' /tmp/rallarmekk-fjern.sh")
	return os.execute("sh /tmp/rallarmekk-fjern.sh '" .. mappe .. "' >/tmp/rallarmekk-fjern.log 2>&1") == 0
end

local function _sporOmFjerning(meta, mappe)
	local window = Window("text_list", meta:string("MINEFUNK_FJERN_TITTEL"))
	local menu = SimpleMenu("menu")
	menu:setHeaderWidget(Textarea("help_text", meta:string("MINEFUNK_FJERN_TEKST")))
	menu:addItem({
		text = meta:string("MINEFUNK_FJERN_JA"), sound = "WINDOWSHOW",
		callback = function()
			if _fjernAlt(mappe) then
				appletManager:callService("reboot")
			else
				menu:setHeaderWidget(Textarea("help_text", meta:string("MINEFUNK_FJERN_FEIL")))
			end
		end,
	})
	menu:addItem({
		text = meta:string("MINEFUNK_FJERN_NEI"), sound = "WINDOWHIDE",
		callback = function()
			os.remove(MERKE)
			window:hide()
		end,
	})
	window:addWidget(menu)
	window:show()
end

function configureApplet(meta)
	local tettet, grunn = pcall(_tettRoonFeil)
	if not tettet then log:error("MineFunksjoner: ", tostring(grunn)) end

	if lfs.attributes(MERKE, "mode") ~= "file" then return end
	local mappe = _appletsMappe()
	if not mappe or lfs.attributes(mappe .. "/TouchRallarMekk", "mode") then return end
	-- Etter at fliser og hjemmeskjerm er på plass
	Timer(15000, function()
		local ok, feil = pcall(_sporOmFjerning, meta, mappe)
		if not ok then log:error("MineFunksjoner: ", tostring(feil)) end
	end, true):start()
end
