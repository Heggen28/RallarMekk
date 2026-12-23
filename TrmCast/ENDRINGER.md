# TrmCast 0.2.2.c1

Bygger på kildekoden til 0.2.2. Go-koden er den samme, bortsett fra versjonsnummeret.

- **0.2.2 startet ikke på vanlig Linux, heller ikke på piCorePlayer** (`plugin/TrmCast/Daemon.pm`). Lyrion oppgir arkitekturen som `aarch64-linux` eller `x86_64-linux`, mens 0.2.2 krevde nøyaktig `aarch64` eller `x86_64`. Derfor meldte pluginen «støtter ikke dette miljøet». Det samme gjaldt FreeBSD (`amd64-freebsd`).
- På Linux og FreeBSD spørres nå kjernen først. Verdien fra Lyrion er maskinen Perl ble bygget på, og det kan være en annen.
- Ny test med verdiene Lyrion oppgir: `perl TrmCast/test/platform.pl`.

---

# TrmCast 0.2.2

Bygger på kildekoden til 0.2.1.c5. Bygging og testing er beskrevet i `README.md`.

## Nytt i 0.2.2

- **Ingen tomgangskoblinger mot Cast-port 8009** (`cmd/trmcast/main.go`, `internal/mdns/scanner.go`, `internal/castv2/client.go`, `internal/bridge/player.go`, `internal/bridge/screen.go`).
  - Avslåtte og ukjente enheter åpner nå **0** TCP/HTTP-forbindelser og følges kun passivt via mDNS (`LastSeen` + unicast mDNS på UDP `5353`).
  - Påslåtte enheter og følgeskjermer åpner aldri rå TCP-koblinger til port `8009` i tomgang. Helsesjekk bruker eksisterende TLS-forbindelse, ferske mDNS-svar og ufarlig HTTP `:8008/setup/eureka_info`.
  - Tilstanden `port_wedged` settes kun når en faktisk CastV2 TLS-tilkobling til `8009` feiler samtidig som HTTP `:8008/setup/eureka_info` svarer, og tømmes automatisk dersom enheten starter på nytt (lavere `uptime`) eller svarer på TLS igjen.
- **Utvidet til 9 miljøer** (`build.sh`, `plugin/TrmCast/Daemon.pm`):
  - Lagt til bygg for `linux/arm` (`GOARM=7` og `GOARM=6`), `linux/386`, `darwin/arm64`, `darwin/amd64` og `freebsd/amd64` i tillegg til `linux/arm64`, `linux/amd64` og `windows/amd64`.
  - Fjernet feilaktig tilbakefall til `trmcast-linux-aarch64` i `Daemon.pm`. Ukjente eller ustøttede miljøer gir nå en tydelig feilmelding både i serverloggen og på innstillingssiden i Lyrion.
- **Forbedret foreldrevakt (`parentwatch`) på alle plattformer:**
  - Lagt til `kqueue` (`EVFILT_PROC` / `NOTE_EXIT`) + reparent-/ESRCH-sjekk for macOS og FreeBSD (`parentwatch_bsd.go`).
  - Tettet oppstartsvindu og subreaper-tilfeller på Linux og øvrige Unix-systemer (`initialPPID` + umiddelbar sjekk etter `prctl`), med automatisk enhetstest (`parentwatch_test.go`).
- **macOS karantenefjerning og signeringssjekk:** `Daemon.pm` fjerner automatisk `com.apple.quarantine` via `/usr/bin/xattr` på macOS før oppstart, og `build.sh` bevarer Go-linkerens ad-hoc `LC_CODE_SIGNATURE` uten ekstern `strip`.
- **Tydelig LAME-varsling på innstillingssiden:** Innstillingssiden sier nå tydelig fra dersom `lame` mangler på Lyrion-serveren både før og etter at MP3 velges på en enhet.
- **Ende-til-ende-test av kompilert binærfil (`e2e_binary_test.go`) og `README.md`** med ærlig oversikt over hva som faktisk er testet live mot hva som kun er krysskompilert.
- **Oppdatert plugin-ikon** (`plugin-ikon.png`).

---

# TrmCast 0.2.1.c5

Bygger på kildekoden til 0.2.0. `./build.sh` lager pakken, `cd daemon && go test ./...` kjører testene.

## Nytt i c5

- **Vis info fra** (`bridge/screen.go`, `bridge/lyrion.go`, `castv2/picture.go`, `display/render.go`, ny kolonne på innstillingssiden). En Cast-enhet med skjerm kan vise omslag, tittel, artist og album fra en hvilken som helst spiller i Lyrion, også WiiM, Boom og Touch. Bildet tegnes på serveren og byttes når sporet eller radioteksten skifter. Lagres som `follow` (spillerens MAC) i `trmcast.json`.
  - Skjermen er fortsatt en vanlig spiller. Egen avspilling vinner alltid, og infoen kommer tilbake når skjermen er ledig (sjekkes hvert 15. sekund).
  - Bildet fjernes 45 sekunder etter stopp og etter 5 minutter på pause.
  - Noe annet på skjermen avbrytes ikke, en TV i hvilemodus vekkes ikke, og volumet røres ikke.
  - Lukker noen bildet på skjermen, kommer det først tilbake ved neste spor. Kan skjermen ikke hente bildet, lukkes visningen, så skjermen ikke blir stående svart.
- **Albumbildet mangler ikke lenger.** Lyrion ble aldri spurt om bilde-ID-en (taggen `c`), og lenker som starter med `/imageproxy/`, ble forkastet.
- **Teksten lå ett spor bak** når spor fulgte etter hverandre, fordi Lyrion fortsatt regner forrige spor som det gjeldende når neste sendes. Pluginen svarer nå på spørringen `trmcast streaming` med sporet som er på vei.
- **Sangtittelen fra radiostasjoner** når Lyrion (`stream/proxy.go`, `slimproto/client.go`). Broen ba ikke stasjonen om titler og kastet dem den fikk, så Lyrion viste bare stasjonsnavnet når stasjonen ble spilt direkte.
- **Tittel og bilde for radio og andre spor der Lyrion sender varigheten som tekst** (`bridge/lyrion.go`). Hele svaret ble forkastet, og enheten viste bare navnet på rommet.
- **Kort brudd på forbindelsen midt i et spor** (`stream/proxy.go`). Enheten kan nå hente lyden videre fra samme sted oftere. Før kunne systemet ha mer lyd i kø enn broen tok vare på, og da måtte sporet startes på nytt fra riktig sekund.
- Eget ikon på plugin-siden.
- Knappen heter «Restart TrmCast».
- Ny avhengighet: `golang.org/x/image` (tegning av tekst, lesing av WebP). Skriften er Inter (SIL Open Font License, `display/fonts/LICENSE.txt`). Tegn som ikke finnes i Inter, for eksempel japanske, vises som tomme ruter.

## Nytt i c4

- **En gammel adresse brukes aldri til avspilling eller volum.** I c3 ble den brukt ubekreftet etter 3 sekunder, og musikken kunne gå til feil rom hvis ruteren hadde byttet om på adressene. Nå brukes den bare til å spørre direkte hvem som er der (mDNS rett til adressen), i tillegg til det vanlige søket. Svaret inneholder enhetens egen ID.

## Nytt i c3, etter andre runde av den uavhengige kontrollen

- **Ett tapt søk stopper ikke musikken lenger** (`mdns/scanner.go`, `bridge/player.go`). Søket gjentas hvert sekund så lenge en enhet i bruk mangler adresse, i inntil ett minutt etter oppstart og 15 sekunder etter et nytt trykk på spill.
- **Avspilling venter på adressen** i inntil 15 sekunder i stedet for å feile med «device endpoint unknown».
- **Siste adresse huskes** fra `trmcast-status.json` (endret i c4).
- Volumet settes før første spor når enheten ikke var funnet da Lyrion sendte det.

## Nytt i c2, etter den uavhengige kontrollen

- **Volumet er 1:1 begge veier** (`bridge/volume.go`). 0.2.1.c brukte en egen kurve, så 50 i Lyrion ble 0,37 på enheten, og et volum satt på enheten hoppet tilbake. Vrir noen raskt på enheten, ender Lyrion på siste verdi. TV-er med låst volum endrer ikke volumet i Lyrion.
- **Pause og spill på selve enheten** eller i Google Home når Lyrion. En pause fra Lyrion som ikke kom fram fordi forbindelsen var nede, sendes på nytt.
- Har spilleren fast volum i Lyrion, rører ikke broen volumet på enheten.

## Rettet i 0.2.1.c

1. **Lange spor ble kuttet etter 2 MiB** (`stream/proxy.go`). `replayBuffer.Write` venter nå når bufferen er full av data leseren ikke har fått. Lyrion bremses dermed til Chromecastens tempo. Faller en leser likevel ut av bufferen, brytes forbindelsen i stedet for å avsluttes som et ferdig spor. `Range` fra en senere posisjon får 206 med riktig `Content-Range`.
2. **Raske sporbytter, spoling og treg STOP** (`bridge/player.go`, `bridge/ops.go`, `castv2/client.go`). Hvert spor har et nummer (`gen`), og alt som hører til et eldre nummer, forkastes. Status godtas bare fra `mediaSessionId` til siste LOAD. Kommandoer til én enhet kjøres i rekkefølge, og en ny start avbryter en gammel.
3. **Stopp mens 8009 er nede** sendes når forbindelsen er tilbake (prøver i inntil 2 minutter).
4. **Helsestatus** sjekkes hvert 15. sekund, så avslåtte enheter blir «Frakoblet». «Rydd bort frakoblede» virker uten omstart.
5. **Import fra castbridge.xml** leser `<mode>` og oversetter `&amp;` og lignende.
6. **Nytt navn** når Lyrion uten omstart. Det samme gjelder innstillingene under Avansert, unntatt porten, som fortsatt starter tjenesten på nytt.
7. **Nulltegn** i slutten av navnet fra Lyrion fjernes.
8. **LAUNCH_ERROR** gir ett nytt forsøk etter 1 sekund.
9. **LAME:** siden varsler når en enhet står på MP3 og LAME mangler.

## Funnet underveis og rettet

- MP3 ble laget med 128 kbps, fordi Lyrion ikke hadde noen grense for spilleren. `Plugin.pm` setter 320 kbps for rom med MP3, og fjerner grensen når rommet går tilbake til FLAC. En grense brukeren har valgt selv, beholdes.
- Ble volumet endret før avspilling mens Cast-appen alt var åpen, ble LOAD sendt uten CONNECT til appen, og enheten svarte ikke.
- Et svar som kom samtidig med et brudd, kunne sendes på en lukket kanal og krasje hele tjenesten.
- `LOAD_FAILED` ble regnet som vellykket.
- En død enhet kunne holde igjen søket etter andre enheter.
- Mister enheten strømmen midt i et spor, ber broen Lyrion fortsette fra samme sted når enheten er tilbake. Har noen andre tatt over enheten, stopper Lyrion.

## Ikke prøvd

Ekte Chromecaster, høyttalergrupper, Nest Hub og TV-er, Windows-utgaven, og Pi-utgaven på en ekte Pi (kjørt i emulator).
