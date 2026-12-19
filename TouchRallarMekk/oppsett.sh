# Selvoppsett for RallarMekk på Squeezebox Touch (pakken fra Applet-installasjon).
# Kjøres av TouchRallarMekkMeta.lua én gang etter hver installasjon eller oppdatering.
# Gjør det verktoy/inst.sh gjorde, men uten SSH, uten MAC-sjekk og uten nøkkel:
#   sjekk av pakke og plass, sikkerhetskopi, egne faste fliser beholdes, applets kopieres,
#   TileFavorites-innstillinger, og skjermsparervalg første gang TRM legges inn.
# Bruk: sh oppsett.sh <mappen til TouchRallarMekk-appleten>
# ROT kan settes for prøvekjøring utenfor Touch-en.
trap '' HUP PIPE
I=$1
[ -n "$I" ] && [ -f "$I/pakke.tar.gz" ] || { echo FEIL-PAKKE-MANGLER; exit 2; }
rm -rf "$I/pakke"
if ! { mkdir -p "$I/pakke" && tar -xzf "$I/pakke.tar.gz" -C "$I/pakke"; }; then
  rm -rf "$I/pakke"; echo FEIL-UTPAKKING; exit 2
fi
A=$(dirname "$I")
P=$ROT/etc/squeezeplay/userpath/settings
S=$P/ScreenSavers.lua
APPLETS="TileFavorites TrmApp YrWeather Bilderamme MineFunksjoner Nattsenking Vekkerskjerm"

for d in $APPLETS; do
  [ -f "$I/pakke/$d/${d}Applet.lua" ] && [ -f "$I/pakke/$d/${d}Meta.lua" ] || { echo "FEIL-PAKKE $d"; exit 2; }
done
TRENGER=$(du -sk "$I/pakke" | tail -1 | awk '{print $1}')
FRI=$(df -k "$A" | tail -1 | awk '{print $(NF-2)}')
# Plass til nye applets og sikkerhetskopi av de gamle, pluss margin
[ "$FRI" -gt $((TRENGER * 2 + 500)) ] 2>/dev/null || { echo "FEIL-PLASS fri=$FRI trenger=$TRENGER"; exit 2; }

FORSTE=ja
{ [ -d "$A/YrWeather" ] || [ -d "$A/Bilderamme" ]; } && FORSTE=nei

# Sikkerhetskopi av applets og innstillinger
K=$ROT/etc/squeezeplay/for-trm-$(date +%Y%m%d-%H%M%S)
mkdir -p "$K" || { echo FEIL-KOPI; exit 4; }
for d in $APPLETS; do
  if [ -d "$A/$d" ]; then cp -r "$A/$d" "$K/" || { echo "FEIL-SIKKERHETSKOPI $d"; exit 4; }; fi
done
[ ! -d "$P" ] || cp -r "$P" "$K/settings_backup" || true

# Egne faste fliser på Touch-en beholdes
HADDE=nei
if [ -f "$A/TileFavorites/FixedTiles.lua" ]; then
  cp "$A/TileFavorites/FixedTiles.lua" "$I/pakke/TileFavorites/FixedTiles.lua" || { echo FEIL-FASTE; exit 4; }
  HADDE=ja
fi

for d in $APPLETS; do
  if ! { rm -rf "$A/$d" && cp -r "$I/pakke/$d" "$A/"; }; then
    echo "FEIL-KOPI $d, legger tilbake sikkerhetskopien"
    for g in $APPLETS; do
      [ ! -d "$K/$g" ] || { rm -rf "$A/$g"; cp -r "$K/$g" "$A/"; }
    done
    exit 4
  fi
done

mkdir -p "$P"
if [ ! -f "$P/TileFavorites.lua" ]; then
  F=0; [ "$HADDE" = nei ] || F=1
  echo "settings = {alarm=0,faste=$F,}" > "$P/TileFavorites.lua"
fi
if [ "$FORSTE" = ja ]; then
  T=$(sed -n 's/.*timeout *= *\([0-9][0-9]*\).*/\1/p' "$S" 2>/dev/null | head -1)
  [ -n "$T" ] || T=30000
  cat > "$S" <<SLUTT
settings = {
 whenStopped = "YrWeather:openScreensaver",
 whenPlaying = "TileFavorites:openScreensaver",
 whenOff = "Bilderamme:openScreensaver",
 timeout = $T,
}
SLUTT
fi

# Merke: disse appletene kom fra Applet-installasjon. MineFunksjoner/fjern.sh bruker det når pakken fjernes.
M=$ROT/etc/squeezeplay/rallarmekk-fra-installasjon
[ -f "$M" ] || { echo "FORSTE=$FORSTE"; echo "KOPI=$K"; } > "$M"

# Behold den første og den nyeste sikkerhetskopien, så flash-minnet ikke fylles av oppdateringer
BEHOLD=$(sed -n 's/^KOPI=//p' "$M" | head -1)
# (bare kopier dette skriptet har laget: for-trm-<dato>)
for g in "$ROT"/etc/squeezeplay/for-trm-[0-9]*; do
  [ -d "$g" ] || continue
  [ "$g" = "$BEHOLD" ] || [ "$g" = "$K" ] || rm -rf "$g"
done

rm -rf "$I/pakke" "$I/pakke.tar.gz"
sync
echo "FORSTE=$FORSTE"
echo "SIKKERHETSKOPI=$K"
echo FERDIG
