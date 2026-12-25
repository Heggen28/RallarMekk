# Kjøres på Touch-en. Legger inn TRM 2.0 (TileFavorites, TrmApp, YrWeather, Bilderamme, MineFunksjoner, Nattsenking, Vekkerskjerm).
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

I=${I:-/tmp/altiett-inn}
. "$I/valg.txt"
M=$(cat "$ROT"/sys/class/net/*/address 2>/dev/null | tr 'A-F' 'a-f')
[ -n "$MAC" ] || { echo FEIL-MAC-MANGLER; exit 3; }
case "$M" in *$MAC*) ;; *) echo FEIL-TOUCH; exit 3;; esac
A=$ROT/usr/share/jive/applets
P=$ROT/etc/squeezeplay/userpath/settings
S=$P/ScreenSavers.lua
[ -d "$A" ] || { echo FEIL-MAPPE; exit 2; }
for f in TileFavorites/TileFavoritesApplet.lua TrmApp/TrmAppApplet.lua TrmApp/TrmAppMeta.lua YrWeather/YrWeatherApplet.lua Bilderamme/BilderammeApplet.lua MineFunksjoner/MineFunksjonerApplet.lua Nattsenking/NattsenkingApplet.lua Vekkerskjerm/VekkerskjermApplet.lua; do
  [ -f "$I/$f" ] || { echo "FEIL-PAKKE $f"; exit 2; }
done
[ -x "$ROT/etc/init.d/squeezeplay" ] || { echo FEIL-OMSTART-MANGLER; exit 2; }
# Compute required space from actual file sizes ($I lives in /tmp, separate from target storage).
NYE_KB=$(sum_kb \
  "$I/TileFavorites" "$I/TrmApp" "$I/YrWeather" "$I/Bilderamme" \
  "$I/MineFunksjoner" "$I/Nattsenking" "$I/Vekkerskjerm")
KOPI_KB=$(sum_kb \
  "$A/TileFavorites" "$A/TrmApp" "$A/YrWeather" "$A/Bilderamme" \
  "$A/MineFunksjoner" "$A/Nattsenking" "$A/Vekkerskjerm" "$P")
FRI=$(df -k "$A" 2>/dev/null | tail -1 | awk 'NF>=3 {print $(NF-2)}')
if is_pos_int "$NYE_KB" && is_uint "$KOPI_KB"; then
  TRENGER=$((NYE_KB + KOPI_KB + 500))
else
  TRENGER=$NYE_KB
fi
if ! is_pos_int "$NYE_KB" || ! is_uint "$KOPI_KB" || ! is_pos_int "$FRI" || [ "$FRI" -lt "$TRENGER" ]; then
  echo "FEIL-PLASS fri=$FRI trenger=$TRENGER"
  exit 2
fi

FORSTE=ja
KIDS_MODE=${KIDS_MODE:-nei}
[ -d "$A/YrWeather" ] || [ -d "$A/Bilderamme" ] && FORSTE=nei
[ "$KIDS_MODE" = ja ] && FORSTE=nei

# Sikkerhetskopi før installasjon (både applets og userpath/settings)
K=$ROT/etc/squeezeplay/for-trm-v2-$(date +%Y%m%d-%H%M%S)
[ ! -e "$K" ] || K="$K-$$"
mkdir -p "$K" || { echo FEIL-KOPI; exit 4; }
for d in TileFavorites TrmApp YrWeather Bilderamme MineFunksjoner Nattsenking Vekkerskjerm; do
  if [ -d "$A/$d" ]; then
    cp -r "$A/$d" "$K/" || { rm -rf "$K"; echo "FEIL-SIKKERHETSKOPI $d"; exit 4; }
  fi
done
if [ -d "$P" ]; then
  cp -r "$P" "$K/settings_backup" || { rm -rf "$K"; echo "FEIL-SIKKERHETSKOPI settings"; exit 4; }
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
