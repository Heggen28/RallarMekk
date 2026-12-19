# Kjøres på Touch-en. Legger inn TRM 2.0 (TileFavorites, TrmApp, YrWeather, Bilderamme, MineFunksjoner, Nattsenking, Vekkerskjerm).
trap '' HUP PIPE
I=${I:-/tmp/altiett-inn}
. "$I/valg.txt"
M=$(cat "$ROT"/sys/class/net/*/address 2>/dev/null | tr 'A-F' 'a-f')
[ -n "$MAC" ] || { echo FEIL-MAC-MANGLER; exit 3; }
case "$M" in *$MAC*) ;; *) echo FEIL-TOUCH; exit 3;; esac
A=$ROT/usr/share/jive/applets
S=$ROT/etc/squeezeplay/userpath/settings/ScreenSavers.lua
[ -d "$A" ] || { echo FEIL-MAPPE; exit 2; }
for f in TileFavorites/TileFavoritesApplet.lua TrmApp/TrmAppApplet.lua TrmApp/TrmAppMeta.lua YrWeather/YrWeatherApplet.lua Bilderamme/BilderammeApplet.lua MineFunksjoner/MineFunksjonerApplet.lua Nattsenking/NattsenkingApplet.lua Vekkerskjerm/VekkerskjermApplet.lua; do
  [ -f "$I/$f" ] || { echo "FEIL-PAKKE $f"; exit 2; }
done
[ -x "$ROT/etc/init.d/squeezeplay" ] || { echo FEIL-OMSTART-MANGLER; exit 2; }
FRI=$(df -k "$A" | tail -1 | awk '{print $(NF-2)}')
[ "$FRI" -gt 1500 ] 2>/dev/null || { echo "FEIL-PLASS $FRI"; exit 2; }

FORSTE=ja
KIDS_MODE=${KIDS_MODE:-nei}
[ -d "$A/YrWeather" ] || [ -d "$A/Bilderamme" ] && FORSTE=nei
[ "$KIDS_MODE" = ja ] && FORSTE=nei

# Sikkerhetskopi før installasjon (både applets og userpath/settings)
K=$ROT/etc/squeezeplay/for-trm-v2-$(date +%Y%m%d-%H%M%S)
mkdir -p "$K" || { echo FEIL-KOPI; exit 4; }
for d in TileFavorites TrmApp YrWeather Bilderamme MineFunksjoner Nattsenking Vekkerskjerm; do
  if [ -d "$A/$d" ]; then cp -r "$A/$d" "$K/" || { echo "FEIL-SIKKERHETSKOPI $d"; exit 4; }; fi
done
if [ -d "$ROT/etc/squeezeplay/userpath/settings" ]; then
  cp -r "$ROT/etc/squeezeplay/userpath/settings" "$K/settings_backup" || true
fi

# Egne faste fliser på Touch-en beholdes som fallback
[ ! -f "$A/TileFavorites/FixedTiles.lua" ] || cp "$A/TileFavorites/FixedTiles.lua" "$I/TileFavorites/FixedTiles.lua"
HADDE=nei; [ ! -f "$A/TileFavorites/FixedTiles.lua" ] || HADDE=ja

for d in TileFavorites TrmApp YrWeather Bilderamme MineFunksjoner Nattsenking Vekkerskjerm; do
  rm -rf "$A/$d" && cp -r "$I/$d" "$A/" || { echo "FEIL-KOPI $d"; exit 4; }
done

P=$ROT/etc/squeezeplay/userpath/settings
mkdir -p "$P"
if [ ! -f "$P/TileFavorites.lua" ]; then
  F=0; [ "$HADDE" = nei ] || F=1
  V=0; [ "$KIDS_MODE" = nei ] || V=1
  echo "settings = {alarm=$V,faste=$F,}" > "$P/TileFavorites.lua"
fi
if [ "$FORSTE" = ja ]; then
  T=$(sed -n 's/.*timeout *= *\([0-9][0-9]*\).*/\1/p' "$S" 2>/dev/null | head -1)
  [ -n "$T" ] || T=30000
  cat > "$S" <<SLUTT
settings = {
 whenStopped = "$STOPPET:openScreensaver",
 whenPlaying = "$SPILLER:openScreensaver",
 whenOff = "$AV:openScreensaver",
 timeout = $T,
}
SLUTT
fi
echo "FORSTE=$FORSTE"
echo "SIKKERHETSKOPI=$K"
if [ -f "$I/nokkel.pub" ]; then
  H=$ROT${HOME:-/root}
  umask 077; mkdir -p "$H/.ssh"
  grep -qF "$(cat "$I/nokkel.pub")" "$H/.ssh/authorized_keys" 2>/dev/null || cat "$I/nokkel.pub" >> "$H/.ssh/authorized_keys"
  echo NOKKEL-LAGT-INN
fi
sync
ls "$A/TileFavorites" "$A/TrmApp" "$A/MineFunksjoner"; df -k "$A" | tail -1
echo FERDIG-KOPI
[ -n "$ROT" ] || ( sleep 3; reboot ) </dev/null >/dev/null 2>&1 &
