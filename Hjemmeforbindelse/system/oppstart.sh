#!/bin/sh
# TRM Hjemmeforbindelse: startes fra /etc/init.d/rcS.local («boot», før squeezeplay), og fra appleten om den mangler
H=/etc/squeezeplay/userpath/hjem
[ -f $H/hjem.conf ] && [ -f $H/id_hjem ] || exit 0
# Ved oppstart: sett serveradressen i begge innstillingsfilene (menyer + spiller) etter av/på,
# så SqueezePlay starter mot riktig sted: 127.0.0.1 (tunnel) når på, LAN-adressen når av.
if [ "$1" = boot ]; then
  . $H/hjem.conf
  if [ "$(cat $H/aktiv 2>/dev/null)" = 0 ]; then IP=${LAN%:*}; else IP=127.0.0.1; fi
  for f in /etc/squeezeplay/userpath/settings/SlimDiscovery.lua /etc/squeezeplay/userpath/settings/Playback.lua; do
    [ -f $f ] && sed -i 's#\(serverInit={[^}]*ip="\)[0-9.]*"#\1'"$IP"'"#' $f
  done
fi
if ! [ -f /tmp/hjem-inetd.pid ] || ! kill -0 $(cat /tmp/hjem-inetd.pid) 2>/dev/null; then
  setsid inetd -f $H/inetd.conf </dev/null >/dev/null 2>&1 &
  echo $! > /tmp/hjem-inetd.pid
fi
if ! [ -f /tmp/hjem.pid ] || ! kill -0 $(cat /tmp/hjem.pid) 2>/dev/null; then
  setsid nohup sh $H/hjem.sh </dev/null >/dev/null 2>&1 &
fi
exit 0
