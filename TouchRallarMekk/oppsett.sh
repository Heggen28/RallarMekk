# Selvoppsett for RallarMekk på Squeezebox Touch (pakken fra Applet-installasjon).
# Kjøres av TouchRallarMekkMeta.lua én gang etter hver installasjon eller oppdatering.
# Gjør det verktoy/inst.sh gjorde, men uten SSH, uten MAC-sjekk og uten nøkkel:
#   sjekk av pakke og plass, sikkerhetskopi, egne faste fliser beholdes, applets kopieres,
#   TileFavorites-innstillinger, og skjermsparervalg første gang TRM legges inn.
# Bruk: sh oppsett.sh <mappen til TouchRallarMekk-appleten>
# ROT kan settes for prøvekjøring utenfor Touch-en.
trap '' HUP PIPE

# Unsigned and positive integer checks using BusyBox sh built-ins only.
is_uint() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  return 0
}

is_pos_int() {
  is_uint "$1" && [ "$1" -gt 0 ] 2>/dev/null
}

# Sum byte sizes of regular files across existing directories without du, rounded up to whole KB.
# One ls per directory instead of one process per file: the Touch screen is blocked while this runs,
# and its watchdog restarts the Touch if that takes too long.
sum_kb() {
  {
    for _m in "$@"; do
      [ ! -d "$_m" ] || ls -lAR "$_m"
    done
  } | awk '
    !/^-/ { next }
    $5 ~ /^[0-9]+$/ { s += $5; next }
    { bad = 1 }
    END {
      if (bad) exit 1
      if (s <= 0) print 0
      else printf "%d\n", int((s + 1023) / 1024)
    }
  '
}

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
  [ -f "$I/pakke/$d/${d}Applet.lua" ] && [ -f "$I/pakke/$d/${d}Meta.lua" ] || { rm -rf "$I/pakke"; echo "FEIL-PAKKE $d"; exit 2; }
done
# Compute required space from actual file sizes (du -sk returns 0 on Touch flash).
# $I/pakke is already unpacked on target storage before free space is measured.
NYE_KB=$(sum_kb "$I/pakke")
KOPI_KB=$(sum_kb \
  "$A/TileFavorites" "$A/TrmApp" "$A/YrWeather" "$A/Bilderamme" \
  "$A/MineFunksjoner" "$A/Nattsenking" "$A/Vekkerskjerm" "$P")
FRI=$(df -k "$A" 2>/dev/null | tail -1 | awk 'NF>=3 {print $(NF-2)}')
if is_pos_int "$NYE_KB" && is_uint "$KOPI_KB"; then
  TRENGER=$((NYE_KB + KOPI_KB + 500))
else
  TRENGER=$NYE_KB
fi
# Plass til nye applets og sikkerhetskopi av de gamle, pluss margin
if ! is_pos_int "$NYE_KB" || ! is_uint "$KOPI_KB" || ! is_pos_int "$FRI" || [ "$FRI" -lt "$TRENGER" ]; then
  rm -rf "$I/pakke"
  echo "FEIL-PLASS fri=$FRI trenger=$TRENGER"
  exit 2
fi

FORSTE=ja
{ [ -d "$A/YrWeather" ] || [ -d "$A/Bilderamme" ]; } && FORSTE=nei

# Sikkerhetskopi av applets og innstillinger
K=$ROT/etc/squeezeplay/for-trm-$(date +%Y%m%d-%H%M%S)
[ ! -e "$K" ] || K="$K-$$"
mkdir -p "$K" || { rm -rf "$I/pakke"; echo FEIL-KOPI; exit 4; }
for d in $APPLETS; do
  if [ -d "$A/$d" ]; then
    cp -r "$A/$d" "$K/" || { rm -rf "$K" "$I/pakke"; echo "FEIL-SIKKERHETSKOPI $d"; exit 4; }
  fi
done
if [ -d "$P" ]; then
  cp -r "$P" "$K/settings_backup" || { rm -rf "$K" "$I/pakke"; echo "FEIL-SIKKERHETSKOPI settings"; exit 4; }
fi

# Egne faste fliser på Touch-en beholdes
HADDE=nei
if [ -f "$A/TileFavorites/FixedTiles.lua" ]; then
  cp "$A/TileFavorites/FixedTiles.lua" "$I/pakke/TileFavorites/FixedTiles.lua" || { rm -rf "$K" "$I/pakke"; echo FEIL-FASTE; exit 4; }
  HADDE=ja
fi

for d in $APPLETS; do
  if ! { rm -rf "$A/$d" && cp -r "$I/pakke/$d" "$A/"; }; then
    echo "FEIL-KOPI $d, legger tilbake sikkerhetskopien"
    # Free the unpacked package and the partial copy first, so the backup has room if storage is full
    rm -rf "$I/pakke" "$A/$d"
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
