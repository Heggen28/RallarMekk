# TrmCast 0.2.2.c14

Based on 0.2.2.c13. Only "Show info from" and the `trmcast live` query in `Plugin.pm` have changed. `Silence.pm` and playback/volume in the Cast rooms themselves are unchanged.

- **Reliable live radio detection (`trmcast live`):** Live radio streams show the time of day (`LIVE`) even when another plugin (such as RadioNowPlaying) reports a non-zero song duration on the stream. Podcasts, audiobooks, and streaming/local tracks keep their buffered progress bar and elapsed time.
- **No song covers on live radio:** When live radio plays, the screen always uses the station or programme picture from `trmcast live` (never a song cover injected by another plugin, including non-NRK stations such as P4).
- **Fewer reloads and load logging:** Pure duration jitter no longer reloads the screen, an initial NRK live load waits briefly while the first programme/song metadata is fetched, and each screen load logs its duration and time until `PLAYING`.

**Norsk:** Direkte radio viser nå klokkeslett (`LIVE`) og kanal-/programbilde (aldri låtcover) også når en annen plugin som RadioNowPlaying oppgir låtlengde eller låtcover, blant annet for kanaler utenfor NRK som P4. Podkaster, lydbøker og vanlige låter beholder spilletid og fremdriftslinje som før. Rene lengdeendringer laster ikke lenger skjermen på nytt, og hver innlasting logges med varighet til `PLAYING`.

---

# TrmCast 0.2.2.c13

Based on 0.2.2.c12. Only "Show info from" has changed. `Silence.pm` and playback/volume in the Cast rooms themselves are unchanged.

- **Cast speaker groups in "Show info from":** When the followed Cast player is silent, and a Google Cast group containing it is playing in Lyrion, the screen shows what the group plays (cover, title, artist, progress bar, and time of day for radio), just as when the followed player plays alone.
- Group membership is read from the group's existing CastV2 TLS connection (`urn:x-cast:com.google.cast.multizone`: `MULTIZONE_STATUS`, `DEVICE_ADDED`, `DEVICE_UPDATED`, `DEVICE_REMOVED`) without opening idle connections and without extending the idle timeout.
- While a group is shown, the screen can pause the group, but cannot start it: pressing play on the screen pauses the screen again. Switching between a group and the followed player discards any earlier screen press until the screen has answered the new display.

**Norsk:** Når spilleren i «Vis info fra» står stille mens en Google Cast-gruppe den tilhører spiller i Lyrion, viser skjermen det gruppen spiller (omslag, tittel, artist, fremdriftslinje og klokkeslett for radio), akkurat som når spilleren spiller alene. Gruppemedlemmer leses over gruppens eksisterende TLS-forbindelse uten tomgangskoblinger og uten å forlenge tomgangstiden. Mens en gruppe vises, kan skjermen pause gruppen, men ikke starte den: trykkes spill, settes skjermen på pause igjen.

---

# TrmCast 0.2.2.c12

Based on 0.2.2.c11. Only "Show info from" has changed. `Silence.pm` and playback in the Cast rooms themselves are unchanged.

- **A radio station shows the time of day** on the screen, for example 13:20:05, instead of how long it has played. LIVE and the pause button are as before. Tracks, podcasts and audiobooks still show the time played.
- The time is the local time of the Lyrion server. After a pause, at midnight and when the clocks change, the screen loads its silent file again to show the right time. After a pause shorter than about 5 seconds the clock may be that much behind.
- Anything that Lyrion gives no length for counts as radio.
- Known limit, also in c10 and c11: for 5 minutes after a pause the player stays on the screen. If the device itself goes from paused to playing in that time, without anybody touching it and with the connection intact, the room starts. TrmCast cannot tell that from a press on the button. It has not been seen on a real device.

**Norsk:** Når radio spiller, viser skjermen klokkeslettet, for eksempel 13:20:05, i stedet for spilletiden. LIVE og pauseknappen er som før. Låter, podkaster og lydbøker viser fortsatt spilletid. Klokken er tiden på Lyrion-serveren, og den stilles på nytt etter pause, ved midnatt og når sommertiden begynner eller slutter. Alt Lyrion ikke oppgir lengden på, regnes som radio. Kjent grense, også i c10 og c11: går skjermen av seg selv fra pause til spill i løpet av de fem minuttene etter en pause, starter rommet.

---

# TrmCast 0.2.2.c11

Based on 0.2.2.c10, which must not be installed. Everything about c10 below also applies to c11. Only "Show info from" has changed.

- **A slow screen no longer starts the room by itself.** When the screen needed 3 seconds or more to answer, c10 could take old news from it for somebody pressing pause or play. Now a press counts only when it comes after the screen has answered the last command.
- **Play pressed while Lyrion hangs is dropped**, so that Lyrion does not carry it out when it wakes up.
- **After a crash** the next TrmCast recognises the player that was left on the screen, and closes it or takes it over. To find out, it asks each such screen once after the start.
- The same track was sometimes shown again for a moment as it ended.

**Norsk:** En treg skjerm kan ikke lenger starte rommet av seg selv. I c10 kunne gamle meldinger fra skjermen bli tatt for et trykk. Trykk på spill mens Lyrion henger, blir ikke utført i ettertid. Etter et krasj rydder TrmCast opp i spilleren som ble stående på skjermen.

---

# TrmCast 0.2.2.c10

Based on 0.2.2.c9. `Silence.pm` is unchanged. Playback in the Cast rooms themselves is unchanged.

- **"Show info from" uses the player screen of the device.** The screen plays a silent file with the title, artist, cover and length of the track, instead of showing a picture drawn by TrmCast. The device then shows its own player with a progress bar, as it does for its own music.
- **The button on that screen pauses and starts the player in Lyrion.** Play counts only when the screen has been seen paused and has stayed connected since. A screen that starts playing for any other reason is paused again and does not start the room.
- **Nest Hub:** it says that it is in standby even while it shows something. c9 took that as "switched off" and stopped refreshing the picture.
- **No longer there:** the drawn picture, with the album name. The heading "Default Media Receiver" comes from the device and cannot be removed without a receiver of our own registered with Google.
- The screen closes its player 45 seconds after a stop and 5 minutes after a pause, as before. After that there is no button, so nothing on the screen can start the room.
- The title and cover on a screen cannot be changed without loading the silent file again, so the picture may blink when the track or radio programme changes. The sound in the room is not touched.
- The rooms' own Cast cards, for example in Google Home, have not changed: play on a paused room is still refused, and a radio station keeps the title and cover it had when it started.

**Norsk:** «Vis info fra» bruker nå skjermens egen spillerskjerm med omslag, tittel, artist og fremdriftslinje. Knappen på skjermen setter spilleren i Lyrion på pause og starter den igjen. Spill teller bare når skjermen har stått på pause og har vært tilkoblet hele tiden siden. Begynner skjermen å spille av andre grunner, settes den på pause igjen, og rommet starter ikke. Det tegnede bildet med albumnavn er borte.

---

# TrmCast 0.2.2.c9

Bygger på 0.2.2.c8, med én endring. Programmet og `Silence.pm` er ellers som i c8.

- **Nye Cast-rom:** Lyrion gir nye spillere innstillingen «Stans avspilling midlertidig når av / Fortsett avspilling ved oppstart». Første gang TrmCast ser et rom, endres den til «Stans avspilling midlertidig når av / Behold midlertidig stans ved oppstart». Endrer du innstillingen selv etterpå, lar TrmCast den stå. Et rom som allerede har en annen innstilling enn Lyrions standard, blir ikke endret.

Sperren i `Silence.pm` gjelder fortsatt uansett innstilling: Et TrmCast-rom fortsetter ikke å spille bare fordi det slås på. Det var slik i c8 også.

---

# TrmCast 0.2.2.c8

Bygger på 0.2.2.c7, med én rettelse etter den uavhengige kontrollen. Erstatter c7, som ikke skal installeres. Alt som står om c7 under, gjelder også c8. Hva som er prøvd på ekte høyttalere, står i `README.md`.

- **Vekkerklokke som skulle ringe mens Lyrion hang:** c7 avviste den når Lyrion hadde hengt i mer enn 30 sekunder, fordi TrmCast spurte Lyrion om vekkingen på feil måte. Nå ringer den, som i c6. Henger Lyrion i 45 sekunder eller mer akkurat da klokken skulle ringe, ringer den ikke. Det gjelder også vanlige Lyrion-spillere.

**Presisering om Lyrion som henger:** At c6 startet musikk da Lyrion våknet, er vist i simulering med kunstig klokke. I to prøver mot ekte Lyrion 9.1, stanset i 100 sekunder, holdt også c6 seg stille. Hva som skjedde første gang feilen ble sett, er ikke bevist.

---

# TrmCast 0.2.2.c7

Bygger på 0.2.2.c6. Alt er prøvd med simulerte høyttalere, og en del av det mot ekte Lyrion 9.1. Ingenting i c7 er prøvd på ekte høyttalere ennå. `Silence.pm` er uendret.

## Når kan musikk starte uten et nytt trykk?

Gjennomgangen av koden fant seks steder der musikk kan begynne eller fortsette. Slik er de nå:

| Hva | c6 | c7 |
|---|---|---|
| Stillhet midt i et spor (brudd, tomt mellomlager, treg kilde) | fortsetter etter opptil 30 s uten forbindelse og 60 s med | fortsetter etter høyst **15 s stillhet**, ellers stoppes rommet |
| Neste spor i køen | inntil 60 s etter forrige lyd | inntil **30 s** |
| Spill trykket mens høyttaleren er borte | prøver i 30 s | uendret |
| Spill trykket, og høyttaleren svarer, men spiller ikke | prøver i 60 s | uendret |
| TrmCast krasjer og startes igjen av Lyrion | rom som spilte, fortsetter hvis det skjer innen 30 s | uendret |
| Lyrion har hengt i over 30 s og våkner | utfører gamle trykk og starter spor som sto og spilte | **ingenting starter** de første 10 sekundene |

**Valget for korte brudd:** Et brudd på forbindelsen er ikke det samme som stillhet, fordi høyttaleren ofte spiller videre på det den har hentet. Når forbindelsen er tilbake, regner TrmCast ut av posisjonen i sporet hvor lenge høyttaleren faktisk var stille. Var det mer enn 15 sekunder, stoppes den. Det betyr i bruk:

- Et kort hakk eller et kort brudd stopper ikke musikken.
- Blir det stille lenger enn 15 sekunder, må noen trykke spill igjen. Da starter sporet fra begynnelsen.
- Er forbindelsen borte, kan TrmCast ikke stoppe høyttaleren før den svarer igjen. Begynner den å spille mens den er borte, kan det derfor høres noen sekunder før den stoppes.
- Spilles det radio, eller oppgir høyttaleren ikke posisjonen i sporet, kan ikke all stillhet måles. Da gjelder grensen på 30 sekunder uten forbindelse, som i c6.

## Lyrion som henger

Lyrion svarte en gang ikke på omtrent sju minutter. I simulering av dette startet c6 rom som hadde spilt da Lyrion hang, og den utførte spill-trykk som var flere minutter gamle. Nå gjelder dette når Lyrion har vært taus i mer enn 30 sekunder og våkner uten å ha blitt startet på nytt:

- Et spor som skal starte de første 10 sekundene, avvises, og Lyrion settes i stopp. Spill etter pause avvises også, og rommet blir stående på pause.
- En vekkerklokke som ringer akkurat da, spiller likevel. Lyrion dropper selv vekking som er mer enn ett minutt forsinket.
- Har det gått under 30 sekunder, virker det som ble trykket.
- Rom som spilte, stoppes etter 15 sekunders stillhet også når Lyrion ikke svarer.

## Rettet

- **Sporet slutter mens forbindelsen er borte noen sekunder:** Lyrion går videre til neste spor. Før stoppet den. Det gjelder bare når høyttaleren hadde hentet hele sporet, ikke er startet på nytt, og har vært stille i høyst 15 sekunder. Er det hoppet i sporet, stopper Lyrion som før.
- **`lms_only`:** hvert spor starter på volumet i Lyrion, også når noen brukte knappene på høyttaleren i forrige spor.
- **Volumet settes tilbake i Lyrion rett etter en endring på høyttaleren:** høyttaleren følger nå etter. Før kunne den bli stående på det andre volumet.

## Logg

- Hver volumendring logges med gammel og ny verdi, og om den kom fra Lyrion, fra høyttaleren eller ble holdt tilbake.
- Hver start, pause og stopp logges med hva som utløste den.
- Loggen begynner på nytt ved 2 MB. Forrige del ligger i `trmcast.log.1`.

## Tester

- `synctest_net_test.go` og `synctest_night_test.go` prøver 50 tilfeldige netter med kunstig klokke, med posisjonen i sporet og en Lyrion som henger.
- `synctest_hang_test.go` prøver punktene over. De fleste feiler på c6.
- `synctest_day_test.go` lar fem rom spille, stå på pause og stoppe mens strøm, nett og Lyrion svikter tilfeldig. Ingenting får starte etter mer enn 31 sekunders stillhet uten et trykk, og et trykk skal gi musikk. c6 bryter regelen på 128 av 200 dager, c7 på ingen.
- `TestSilenceNextTrackAfterLongSilence` og `TestSilenceDeviceStopsPlaying` bruker de nye, kortere grensene.

---

# TrmCast 0.2.2.c6

Bygger på 0.2.2.c5, med én rettelse. Alt er prøvd med simulerte høyttalere. Ingenting er prøvd på ekte høyttalere ennå.

- **Høyttaleren skifter volum rett før første lyd**, like etter at den fikk Lyrions volum: i c5 spilte den videre på sitt eget volum, og Lyrion fulgte etter. Nå sendes Lyrions volum en gang til når lyden starter. Det gjelder både nytt spor og spill etter pause.

Ny test: `TestSilenceVolumeJumpsBeforeFirstSound`. Begge tilfellene feiler på c5. `TestBridgeCoalesceStreamAndVolumeEchoSuppression` godtar nå at volumet sendes to ganger før et spor, fordi høyttalerparet i testen melder feil volum før første lyd.

---

# TrmCast 0.2.2.c5

Bygger på 0.2.2.c4 og retter volumet etter en pause. Alt er prøvd med simulerte høyttalere. Ingenting er prøvd på ekte høyttalere ennå.

- **Høyttaleren skrus opp under pause, og forbindelsen brytes:** i c4 glemte TrmCast at volumet måtte settes tilbake, så musikken fortsatte på høyttalerens volum. Nå godtas aldri et volum fra et rom som er stille, heller ikke når forbindelsen kommer tilbake.
- **Lyrions volum sendes alltid før en pause avsluttes**, uansett hva som har skjedd imens.
- **Høyttaleren skrus opp i samme øyeblikk som noen trykker spill:** Lyrions volum gjelder.
- Med `volume_mode` satt til `lms_only` gjelder det samme.

To nye tester i `silence_test.go` med ti tilfeller. Fem av dem feiler på c4.

---

# TrmCast 0.2.2.c4

Bygger på 0.2.2.c3 og retter det den uavhengige kontrollen fant. Alt er prøvd med simulerte høyttalere. Ingenting er prøvd på ekte høyttalere ennå.

- **Forbindelsen brytes under pause, og høyttaleren begynner å spille:** c3 merket det ikke. Nå kobler TrmCast til igjen, først etter 3 sekunder og så stadig sjeldnere (høyst 5 minutter mellom forsøkene). Den leser bare hva høyttaleren gjør. Spiller den sporet vårt, settes den på pause igjen. Musikk fra andre røres ikke.
- **Volum:** Lyrions volum sendes bare til høyttaleren mens rommet spiller. Ellers sendes det rett før neste spor eller før pausen avsluttes. I c3 fikk høyttaleren volumet også når rommet sto stille, for eksempel ved omstart av Lyrion mens en annen app spilte der.
- **Stopp uten hopp i køen:** når TrmCast stopper et rom, meldes ikke sporet lenger som ferdig (`STMu`). I c3 kunne Lyrion rykke fram i køen, så neste trykk på spill ga feil spor.
- **Trege høyttalere:** volumet sendes med én kommando om gangen, og bare det siste gjelder. I c3 kunne svaret på et mellomtrinn komme så sent at det så ut som noen brukte knappene på høyttaleren (39 i stedet for 40).
- **Stopp trykket i det et spor skal fortsette:** TrmCast sjekker en gang til at rommet fortsatt skal spille.
- **Stopp til en høyttaler som ikke svarer:** prøves stadig sjeldnere, men gis ikke opp etter 2 minutter.

Kjent begrensning, også i c3: Slutter et spor mens forbindelsen til høyttaleren er borte noen sekunder, stopper Lyrion i stedet for å gå til neste spor.

Åtte nye tester i `silence_test.go`. Sju av dem feiler på c3. Den åttende, `TestOtherMusicIsLeftAlone`, passer på at musikk fra andre ikke røres. `TestSilenceRestartDuringPlayback` er skjerpet og feiler også på c3.

---

# TrmCast 0.2.2.c3

Bygger på kildekoden til 0.2.2.c2. Målet er at musikk aldri skal starte uten at noen har bedt om det. Alt er prøvd med simulerte høyttalere og ekte Lyrion 9.1. Ingenting er prøvd på ekte høyttalere ennå.

## Årsaken

En høyttaler startet på nytt mens rommet sto på pause. TrmCast meldte da til Lyrion at sporet var ferdig, og Lyrion startet neste spor. Høyttalerens eget volum ble samtidig sendt til Lyrion. CastBridge 3.5.7 gjorde ikke dette, fordi den ikke koblet til igjen etter et brudd og ikke meldte noe til Lyrion.

## Reglene nå

- **TrmCast ber aldri Lyrion om å spille eller gå videre** uten at et spor faktisk er spilt ferdig. Det eneste unntaket er at noen har trykket spill etter en pause der høyttaleren mistet sporet. Da fortsetter samme spor.
- **Pause, stopp og av:** høyttaleren får være i fred. Det kobles ikke til igjen før noen trykker spill. Starter høyttaleren selv å spille under en pause, settes den på pause igjen.
- **Høyttaler som starter på nytt eller mister strømmen under avspilling:** Lyrion stoppes, og musikken kommer ikke tilbake av seg selv. Et nettbrudd under 30 sekunder, der høyttaleren fortsatt spiller, merkes ikke.
- **Spill trykket mens høyttaleren er borte:** TrmCast prøver i 30 sekunder og stopper deretter. Før gikk Lyrion fra spor til spor til høyttaleren var tilbake.
- **Volum:** Lyrions volum settes på høyttaleren før hvert spor og før pausen avsluttes. Volum fra en høyttaler som ikke spiller, sendes aldri til Lyrion.
- **Avspilleren på høyttaleren lukkes** (etter lang pause, eller «Stopp casting»): oppdages med en gang. Under pause forblir rommet på pause, ellers stoppes Lyrion.
- **Lyrion slås av eller startes på nytt:** høyttaleren stoppes. Før spilte den videre med det den alt hadde hentet.

## Sperre i pluginen (`plugin/TrmCast/Silence.pm`)

- Lyrions egen automatiske fortsettelse er slått av for TrmCast-rom, også etter omstart av Lyrion eller maskinen.
- Et rom på pause får aldri tilsendt et nytt spor.
- Er et rom borte fra Lyrion i mer enn 30 sekunder, stoppes det.
- Kan ikke sperren settes opp, for eksempel etter en ny Lyrion-versjon, startes ikke TrmCast.

## Synkroniserte rom

- **Pause i en synkronisert gruppe virker.** I c2 gjorde pause ingenting, fordi Lyrion ventet på et klarsignal TrmCast aldri sendte (`STMl`).
- Lyrions små justeringer mellom rom (pause i noen millisekunder) tolkes ikke lenger som en vanlig pause.
- Et kort brudd mellom TrmCast og Lyrion starter ikke sporet på nytt (`HELO` med flagget `0x4000`).

## Funksjoner som er borte

- Spill-knappen på høyttaleren eller i Google Home starter ikke musikk som er satt på pause. Bruk Lyrion. Pause på høyttaleren virker som før.
- Musikken fortsetter ikke av seg selv etter strømbrudd eller omstart av en høyttaler. Etter slik stopp starter sporet fra begynnelsen, også lydbøker.
- Volum som endres på en høyttaler mens den er stille, erstattes av Lyrions volum når noen trykker spill.
- Mister ett rom i en synkronisert gruppe strømmen, stopper hele gruppen.

## Tester

- 23 nye tester i `daemon/internal/bridge/silence_test.go`. 21 av dem feiler på c2, alle består på c3.
- `perl TrmCast/test/silence.pl /sti/til/slimserver` prøver sperren mot Lyrions egen kode. `perl TrmCast/test/plugin.pl` prøver at pluginen lastes.
- `TestPlaybackContinuesAfterDeviceRestart` krevde at musikken fortsatte av seg selv. Den er erstattet av `TestSilenceRestartDuringPlayback`, som krever at den stopper.

---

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
