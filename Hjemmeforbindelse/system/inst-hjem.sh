#!/bin/sh
# Legger inn TRM Hjemmeforbindelse på en Touch. Pakken er pakket ut i $I (/tmp/hjem-inn).
# Krever hjem.conf i pakken (per hjem). Lager egen nøkkel id_hjem hvis den mangler, skriver offentlig nøkkel til slutt.
I=${I:-/tmp/hjem-inn}
H=/etc/squeezeplay/userpath/hjem
A=/usr/share/jive/applets
K=/etc/squeezeplay/for-hjem-$(date +%Y%m%d-%H%M%S)
[ -f $I/hjem.conf ] || { echo FEIL-CONF; exit 2; }
mkdir -p $K || exit 4
[ -d $H ] && cp -r $H $K/hjem
cp -p /etc/squeezeplay/userpath/settings/SlimDiscovery.lua /etc/squeezeplay/userpath/settings/Playback.lua /etc/squeezeplay/userpath/settings/ChooseMusicSource.lua $K/ 2>/dev/null
mkdir -p $H; chmod 700 $H
for f in hjem.sh svar.sh oppstart.sh inetd.conf hjem.conf; do cp $I/$f $H/$f || exit 4; done
chmod 755 $H/hjem.sh $H/svar.sh $H/oppstart.sh
# Opprett Ed25519-enhetsnøkkel hvis den ikke finnes fra før
[ -f $H/id_hjem ] || dropbearkey -t ed25519 -f $H/id_hjem >/dev/null 2>&1
chmod 600 $H/id_hjem
[ -f $H/aktiv ] || echo 1 > $H/aktiv
# Install Hjemmeforbindelse always, and optional companion applets (MineFunksjoner on Touch, RadioLock on Radio)
for d in Hjemmeforbindelse MineFunksjoner RadioLock; do
  if [ -d "$I/$d" ]; then
    [ -d "$A/$d" ] && cp -r "$A/$d" "$K/"
    rm -rf "$A/$d"
    cp -r "$I/$d" "$A/" || exit 4
  fi
done
# oppstart før squeezeplay: rcS kjører /etc/init.d/rcS.local (om kjørbar) før «squeezeplay start»
R=/etc/init.d/rcS.local
[ -f $R ] && cp -p $R $K/rcS.local
[ -f $R ] || printf '#!/bin/sh\n' > $R
grep -q "hjem/oppstart.sh" $R || echo "sh /etc/squeezeplay/userpath/hjem/oppstart.sh boot  # TRM Hjemmeforbindelse" >> $R
chmod 755 $R
cat $R
echo "KOPI=$K"
echo "NOKKEL=$(dropbearkey -y -f $H/id_hjem | grep ^ssh-)"
sync
echo FERDIG-HJEM
