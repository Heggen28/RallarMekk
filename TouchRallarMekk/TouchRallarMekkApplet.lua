--[[
TouchRallarMekk - selve oppsettet ligger i TouchRallarMekkMeta.lua og oppsett.sh.
Appleten trengs bare for at Applet-installasjon skal kjenne igjen pakken.
--]]

local oo     = require("loop.simple")
local Applet = require("jive.Applet")

module(...)
oo.class(_M, Applet)
