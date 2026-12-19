# Fjerner RallarMekk-appletene etter at pakken er fjernet i Applet-installasjon.
# Kjøres av MineFunksjonerMeta.lua når brukeren svarer ja. Rører bare en Touch der appletene
# kom fra Applet-installasjon (merkefila finnes). Sikkerhetskopiene blir liggende.
# Bruk: sh fjern.sh <applets-mappen>     ROT kan settes for prøvekjøring utenfor Touch-en.
trap '' HUP PIPE
A=$1
M=$ROT/etc/squeezeplay/rallarmekk-fra-installasjon
P=$ROT/etc/squeezeplay/userpath/settings
[ -n "$A" ] && [ -d "$A" ] || { echo FEIL-MAPPE; exit 2; }
[ -f "$M" ] || { echo FEIL-IKKE-FRA-INSTALLASJON; exit 2; }
[ ! -d "$A/TouchRallarMekk" ] || { echo FEIL-PAKKEN-ER-INSTALLERT; exit 2; }

for d in TileFavorites TrmApp YrWeather Bilderamme MineFunksjoner Nattsenking Vekkerskjerm; do
  rm -rf "$A/$d"
  rm -f "$P/$d.lua"
done

# Skjermsparerne: legg tilbake valget fra før første installasjon, ellers Touch-ens standard
VAAR='TileFavorites|YrWeather|Bilderamme'
if grep -Eq "$VAAR" "$P/ScreenSavers.lua" 2>/dev/null; then
  G=$(sed -n 's/^KOPI=//p' "$M" | head -1)/settings_backup/ScreenSavers.lua
  if [ -f "$G" ] && ! grep -Eq "$VAAR" "$G"; then cp "$G" "$P/ScreenSavers.lua"; else rm -f "$P/ScreenSavers.lua"; fi
fi
rm -f "$M"
sync
echo FERDIG
