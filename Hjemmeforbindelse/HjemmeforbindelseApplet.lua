--[[ English overview: Home Connection (HjemmeforbindelseApplet)
     Manages the on-device Dropbear SSH tunnel daemon (hjem.sh) on Squeezebox Touch,
     switching automatically between home LAN and remote tunnel via 127.0.0.1. --]]

--[[
TRM Hjemmeforbindelse
- hjem.sh (i /etc/squeezeplay/userpath/hjem) holder tunnelen og skriver status i /tmp/hjem.status.
- Når den er på: SqueezePlay leter bare etter server på 127.0.0.1 (svar.sh svarer), og spilleren
  flyttes til 127.0.0.1 hvis den står direkte mot Lyrion. Når den er av: vanlig søk og direkte mot Lyrion.
- Roon-modus i TrmApp får være i fred.
--]]
local error, io, os, string, tostring, tonumber, pcall, pairs, type = error, io, os, string, tostring, tonumber, pcall, pairs, type

local oo            = require("loop.simple")
local Applet        = require("jive.Applet")
local Checkbox      = require("jive.ui.Checkbox")
local Framework     = require("jive.ui.Framework")
local SimpleMenu    = require("jive.ui.SimpleMenu")
local Timer         = require("jive.ui.Timer")
local Window        = require("jive.ui.Window")
local Player        = require("jive.slim.Player")
local SlimServer    = require("jive.slim.SlimServer")

local appletManager = appletManager
local jnt           = jnt

module(..., Framework.constants)
oo.class(_M, Applet)

local H = "/etc/squeezeplay/userpath/hjem"

local function _les(fil)
	local f = io.open(fil, "r")
	if not f then return nil end
	local t = f:read("*l")
	f:close()
	return t
end

local function _finnes(fil)
	local f = io.open(fil, "r")
	if f then f:close() return true end
	return false
end

-- Wake hjem.sh out of retry sleep immediately on network transitions
local function _vekkHjem()
	local pid = _les("/tmp/hjem.pid")
	if pid and string.match(pid, "^%d+$") then
		os.execute("kill -USR1 " .. pid .. " 2>/dev/null")
	end
end

function init(self)
	if jnt then
		jnt:subscribe(self)
	end
end

-- Fast-poll during Wi-Fi switches so SlimProto and Cometd reconnect immediately once the new tunnel is up
function notify_networkConnected(self)
	log:info("Hjemmeforbindelse: networkConnected, waking tunnel daemon")
	_vekkHjem()
	self.sistBytte = nil
	self.sistVekk = nil
	if self.hurtigTimer then
		self.hurtigTimer:stop()
		self.hurtigTimer = nil
	end
	self.hurtigTicks = 0
	self.hurtigTimer = Timer(1000, function()
		self.hurtigTicks = (self.hurtigTicks or 0) + 1
		pcall(function() self:_vakt() end)
		local lp = Player:getLocalPlayer()
		local srv = lp and lp:getSlimServer()
		local host = srv and (string.match(srv:getIpPort() or "", "^([^:]+)") or srv:getIpPort())
		local s = _les("/tmp/hjem.status")
		local ferdig = (s == "Hjemme" or s == "Via internett")
			and _slimprotoMot() == "127.0.0.1"
			and srv and host == "127.0.0.1" and srv:isConnected()
		if ferdig or self.hurtigTicks >= 25 then
			if self.hurtigTimer then
				self.hurtigTimer:stop()
				self.hurtigTimer = nil
			end
		end
	end)
	self.hurtigTimer:start()
end

local function _aktiv()
	return _les(H .. "/aktiv") ~= "0"
end

local function _lanIp()
	local f = io.open(H .. "/hjem.conf", "r")
	if not f then return nil end
	local t = f:read("*a")
	f:close()
	return string.match(t, '\nLAN="([%d%.]+):') or string.match(t, '^LAN="([%d%.]+):')
end

-- Hvem er spillerens SlimProto-forbindelse (TCP 3483) koblet til? Leses fra /proc/net/tcp.
local function _slimprotoMot()
	local f = io.open("/proc/net/tcp", "r")
	if not f then return nil end
	local mot
	for l in f:lines() do
		local ra, rp, st = string.match(l, "^%s*%d+:%s+%x+:%x+%s+(%x+):(%x+)%s+(%x+)")
		if ra and rp == "0D9B" and st == "01" then
			local a, b, c, d = string.match(ra, "(%x%x)(%x%x)(%x%x)(%x%x)")
			mot = tonumber(d, 16) .. "." .. tonumber(c, 16) .. "." .. tonumber(b, 16) .. "." .. tonumber(a, 16)
		end
	end
	f:close()
	return mot
end

function _status(self)
	if not _aktiv() then return "Av" end
	return _les("/tmp/hjem.status") or "Ingen kontakt"
end

function _statusTekst(self)
	local s = self:_status()
	local n = "HJEM_INGEN"
	if s == "Hjemme" or s == "Hjemme (direkte)" then n = "HJEM_HJEMME"
	elseif s == "Via internett" then n = "HJEM_UTE"
	elseif s == "Av" then n = "HJEM_AV" end
	return tostring(self:string(n))
end

-- Tjeneste for Mine funksjoner: «Hjemmeforbindelse: Hjemme»
function hjemStatusTekst(self)
	if not _finnes(H .. "/hjem.conf") then return nil end
	return tostring(self:string("HJEM_TITTEL")) .. ": " .. self:_statusTekst()
end

function hjemOpen(self)
	return self:openSettings()
end

local function _poll(onsket)
	pcall(function()
		local choose = appletManager:loadApplet("ChooseMusicSource")
		if not choose then return end
		local cs = choose:getSettings()
		local lik = cs.poll ~= nil
		if lik then
			for k in pairs(onsket) do if not cs.poll[k] then lik = false end end
			for k in pairs(cs.poll) do if not onsket[k] then lik = false end end
		end
		if lik then return end
		cs.poll = onsket
		appletManager:callService("setPollList", onsket)
		choose:storeSettings()
		log:info("Hjemmeforbindelse: søkeliste satt")
	end)
end

-- Når spilleren står der den skal: sørg for at begge innstillingsfilene (Playback.lua og
-- SlimDiscovery.lua) har samme serveradresse, så neste oppstart går rett dit.
local function _lagreServer(ip)
	for _, navn in pairs({ "Playback", "SlimDiscovery" }) do
		pcall(function()
			local a = appletManager:loadApplet(navn)
			local s = a and a:getSettings()
			if s and s.serverInit and s.serverInit.ip ~= ip then
				s.serverInit.ip = ip
				a:storeSettings()
				log:info("Hjemmeforbindelse: ", navn, " serverInit = ", ip)
			end
		end)
	end
end

local function _findServerByIp(targetIp)
	for _, s in SlimServer:iterate() do
		local ipPort = s:getIpPort() or ""
		local host = string.match(ipPort, "^([^:]+)") or ipPort
		if host == targetIp then return s end
	end
	return nil
end

function _bytt(self, ip, tving)
	local naa = os.time()
	if not tving and self.sistBytte and naa - self.sistBytte < 20 then return end
	self.sistBytte = naa
	log:info("Hjemmeforbindelse: flytter spilleren til ", ip, tving and " (ny tunnel)" or "")
	local okTrm = false
	if _finnes("/usr/share/jive/applets/TrmApp/TrmAppApplet.lua") then
		okTrm = pcall(function()
			local trm = appletManager:loadApplet("TrmApp")
			if trm and trm._switchLocalPlayerToIp then
				if tving then
					local sOld = _findServerByIp(ip)
					if sOld then pcall(function() sOld:disconnect() end) end
				end
				trm:_switchLocalPlayerToIp(ip, function(ok, melding)
					log:info("Hjemmeforbindelse: ", tostring(melding))
				end)
			else
				error("TrmApp mangler")
			end
		end)
	end
	if not okTrm then
		-- Standalone switch without TrmApp (e.g. Squeezebox Radio): discover 127.0.0.1 and move slimproto directly
		local lp = Player:getLocalPlayer() or Player:getCurrentPlayer()
		if not lp then return end
		local attempts = 0
		local tryConnect
		tryConnect = function()
			attempts = attempts + 1
			pcall(function() appletManager:callService("discoverPlayers") end)
			local srv = _findServerByIp(ip)
			if srv then
				if tving then
					pcall(function() srv:disconnect() end)
				end
				pcall(function() srv:connect() end)
				pcall(function()
					if lp.slimproto then
						pcall(function() srv:addLocallyRequestedServer(srv) end)
						lp.slimproto:disconnect()
						lp.slimproto:connect(srv)
					elseif lp.connectToServer then
						lp:connectToServer(srv)
					end
				end)
				local cp = Player:getCurrentPlayer()
				if not cp or cp == lp then
					pcall(function() Player:setCurrentPlayer(lp) end)
				end
				_lagreServer(ip)
				log:info("Hjemmeforbindelse: moved local player directly to ", ip)
				return
			end
			if attempts < 8 then
				Timer(700, tryConnect, true):start()
			else
				log:warn("Hjemmeforbindelse: server not found for ", tostring(ip))
			end
		end
		tryConnect()
	end
end

-- Lyrion-pluginen TrmHjemmeforbindelse (Innstillinger > Avansert): meld status og les av/på.
-- aktivNy (0/1) sendes når brukeren slår av/på her på Touch-en, så serveren får samme valg.
-- Svarer ikke serveren (eller pluginen mangler), gjelder det lokale valget.
function _synk(self, aktivNy)
	pcall(function()
		local lp = Player:getLocalPlayer()
		local srv = lp and lp:getSlimServer()
		if not srv or not srv:isConnected() then return end
		local req = { "trm", "hjem", "status:" .. self:_status() }
		if aktivNy ~= nil then req[#req + 1] = "aktiv:" .. aktivNy end
		srv:userRequest(function(chunk, err)
			if err or not chunk or type(chunk.data) ~= "table" then return end
			local a = tonumber(chunk.data.aktiv)
			if a == nil or aktivNy ~= nil then return end
			if (a == 1) ~= _aktiv() then
				log:info("Hjemmeforbindelse: av/på fra Lyrion = ", a)
				local f = io.open(H .. "/aktiv", "w")
				if f then f:write(a == 1 and "1\n" or "0\n") f:close() end
				self.sistBytte = nil
			end
		end, lp:getId(), req)
	end)
end

-- Kjøres hvert 5. sekund fra Meta
function _vakt(self)
	if not _finnes(H .. "/hjem.conf") then return end

	-- hvert 30. sekund: meld status til Lyrion og les av/på derfra
	self.teller = ((self.teller or 0) + 1) % 6
	if self.teller == 1 then self:_synk() end

	-- tunnelskriptet skal alltid kjøre (det står selv i «Av» når av er valgt)
	local pid = _les("/tmp/hjem.pid")
	if not pid or not _finnes("/proc/" .. pid .. "/stat") then
		if not self.sistStart or os.time() - self.sistStart > 30 then
			self.sistStart = os.time()
			log:warn("Hjemmeforbindelse: starter hjem.sh")
			os.execute("sh " .. H .. "/oppstart.sh")
		end
	end

	local roon = false
	if _finnes("/usr/share/jive/applets/TrmApp/TrmAppApplet.lua") then
		pcall(function()
			local t = appletManager:loadApplet("TrmApp")
			roon = t and t:getSettings()["roon_valgt"] and true or false
		end)
	end
	if roon then return end

	local lan = _lanIp()
	local mot = _slimprotoMot()
	if _aktiv() then
		_poll({ ["127.0.0.1"] = "127.0.0.1" })
		local s = _les("/tmp/hjem.status")
		local oppe = _les("/tmp/hjem.oppe") or ""
		local lp = Player:getLocalPlayer()
		local srv = lp and lp:getSlimServer()
		local srvHost = srv and (string.match(srv:getIpPort() or "", "^([^:]+)") or srv:getIpPort())
		local srvOk = (srv and srvHost == "127.0.0.1" and srv:isConnected()) and true or false

		-- Detect when a brand-new dbclient tunnel instance comes up after a network switch or drop
		local nyTunnel = false
		if oppe == "" then
			self.sistOppe = ""
		elseif self.sistOppe == nil then
			self.sistOppe = oppe
		elseif self.sistOppe ~= oppe then
			self.sistOppe = oppe
			nyTunnel = true
		end

		-- mot == nil: spilleren er ikke koblet til (f.eks. startet borte med gammel adresse)
		if (s == "Hjemme" or s == "Via internett") then
			if nyTunnel or mot == nil or mot == lan then
				self:_bytt("127.0.0.1", nyTunnel)
			elseif mot == "127.0.0.1" and not srvOk then
				-- SlimProto (3483) is up, but HTTP/Cometd (9000) is still in reconnect backoff: wake without dropping audio
				local naa = os.time()
				if not self.sistVekk or naa - self.sistVekk >= 5 then
					self.sistVekk = naa
					log:info("Hjemmeforbindelse: reconnecting HTTP/Cometd to 127.0.0.1")
					pcall(function() appletManager:callService("discoverPlayers") end)
					local s127 = (srvHost == "127.0.0.1" and srv) or _findServerByIp("127.0.0.1")
					if s127 then pcall(function() s127:connect() end) end
				end
			end
		elseif s == "Hjemme (direkte)" and (mot == nil or mot == "127.0.0.1") and lan then
			self:_bytt(lan)
		end
		if mot == "127.0.0.1" and (s == "Hjemme" or s == "Via internett") then _lagreServer(mot) end
		if mot == lan and s == "Hjemme (direkte)" then _lagreServer(mot) end
	else
		_poll({ ["255.255.255.255"] = "255.255.255.255" })
		if (mot == nil or mot == "127.0.0.1") and lan then
			self:_bytt(lan)
		end
		if mot and mot == lan then _lagreServer(lan) end
	end
end

function _settAktiv(self, paa)
	local f = io.open(H .. "/aktiv", "w")
	if f then f:write(paa and "1\n" or "0\n") f:close() end
	self.sistBytte = nil
	self:_synk(paa and 1 or 0)
	self:_vakt()
end

function openSettings(self)
	local window = Window("text_list", tostring(self:string("HJEM_TITTEL")), "settingstitle")
	local menu = SimpleMenu("menu")
	local statusLinje = { text = tostring(self:string("HJEM_STATUS")) .. ": " .. self:_statusTekst(), style = "item_no_arrow" }
	menu:addItem(statusLinje)
	menu:addItem({
		text = tostring(self:string("HJEM_PAA")),
		style = "item_choice",
		check = Checkbox("checkbox", function(_, paa) self:_settAktiv(paa) end, _aktiv()),
	})
	menu:addItem({ text = tostring(self:string("HJEM_INFO")), style = "item_no_arrow" })
	window:addWidget(menu)
	window:addTimer(2000, function()
		statusLinje.text = tostring(self:string("HJEM_STATUS")) .. ": " .. self:_statusTekst()
		menu:updatedItem(statusLinje)
	end)
	self:tieAndShowWindow(window)
	return window
end
