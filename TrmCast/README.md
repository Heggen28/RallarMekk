# TrmCast

**TrmCast** er en moderne og stabil Chromecast-bro for Lyrion Music Server (LMS 8.0+), bygget med en statisk Go-tjeneste (`trmcast`) og et oversiktlig Perl-plugin-grensesnitt på norsk og engelsk.

## Hovedfunksjoner

- **Skånsom on-demand TLS (Nest Hub / Fuchsia):** Port `8009` berøres aldri i tomgang — verken på avslåtte eller påslåtte enheter. Ett unntak: En følgeskjerm blir spurt én gang etter at TrmCast har startet, for å lukke en spiller som et krasj har etterlatt. CastV2 TLS-forbindelsen åpnes kun ved faktisk avspilling, volum-/transportstyring eller følgeskjermvisning, og lukkes rent med Cast `CLOSE` og TLS `CloseNotify` etter endt avspilling.
- **Fast HTTP-strømmeport (standard `49200`):** Én fast lokal port for alle enheter, med mottrykksstyrt buffer slik at lange spor aldri kuttes.
- **Følgeskjerm («Vis info fra»):** Cast-enheter med skjerm (f.eks. Nest Hub eller TV) kan vise det en hvilken som helst Lyrion-spiller spiller, mens skjermen er ledig. Skjermen bruker sin egen spillerskjerm med omslag, tittel, artist og fremdriftslinje. Knappen for pause og spill styrer spilleren i Lyrion. Egen avspilling på skjermen vinner alltid.
- **Lydformat per enhet:** Velg mellom `Auto (FLAC 96 kHz)`, `FLAC 48 kHz` og `MP3 48 kHz` per enhet.
- **LAME-varsling for MP3:** Lyrion bruker `lame` til å kode MP3-strømmer. Hvis `lame` ikke er installert på serveren, sier innstillingssiden tydelig fra (FLAC fungerer uten LAME).
- **Foreldrevakt (`parentwatch`):** Hvis Lyrion avsluttes brått (`SIGKILL` / `TerminateProcess`), avslutter `trmcast` automatisk innen under ett sekund på Linux (`PR_SET_PDEATHSIG` + ppid/ESRCH), macOS og FreeBSD (`kqueue EVFILT_PROC/NOTE_EXIT` + ppid/ESRCH) og Windows (`OpenProcess`/`GetExitCodeProcess`).

---

## Kjente problemer

Nest Hub-skjermer kan henge seg slik at port `8009` slutter å svare, og da virker ikke Cast før skjermen er startet på nytt. TrmCast har fjernet tilkoblingene i tomgang, som er en mistenkt årsak, men det er ikke vist at det hjelper. TrmCast kan ikke vekke en skjerm som henger.

Blir det stille i mer enn 15 sekunder midt i et spor, stopper rommet, og noen må trykke spill igjen. Mister ett rom i en synkronisert gruppe strømmen, stopper hele gruppen. Reglene står i `ENDRINGER.md`.

---

## Støttede miljøer

Byggeskriptet lager statiske (`CGO_ENABLED=0`) binærfiler uten eksterne bibliotekavhengigheter for 9 miljøer. På miljøer som ikke støttes, faller ikke pluginen tilbake til en tilfeldig binærfil — den logger og viser en tydelig feilmelding på innstillingssiden i Lyrion.

| Operativsystem | Arkitektur | Binærfil i `Bin/` |
|---|---|---|
| Linux | 64-bit ARM (`aarch64` / `arm64`) | `trmcast-linux-aarch64` |
| Linux | 64-bit x86 (`x86_64` / `amd64`) | `trmcast-linux-x86_64` |
| Linux | 32-bit ARMv7 (`armv7l`, `GOARM=7`) | `trmcast-linux-armv7` |
| Linux | 32-bit ARMv6 (`armv6l`, `GOARM=6`, f.eks. Pi 1 / Zero) | `trmcast-linux-armv6` |
| Linux | 32-bit x86 (`i386` / `i686`) | `trmcast-linux-x86` |
| macOS (Darwin) | Apple Silicon (`arm64`) | `trmcast-macos-arm64` |
| macOS (Darwin) | Intel (`x86_64`) | `trmcast-macos-x86_64` |
| FreeBSD | 64-bit x86 (`amd64` / `x86_64`) | `trmcast-freebsd-x86_64` |
| Windows | 64-bit (`amd64` / `x86_64`) | `trmcast.exe` |

---

## macOS: signering og Gatekeeper

- **Apple Silicon (`darwin/arm64`):** macOS krever på kjernenivå (AMFI) at alle native `arm64`-programmer har en gyldig Mach-O `LC_CODE_SIGNATURE`. Go-kompilatorens innebygde linker legger automatisk inn en gyldig ad-hoc `LC_CODE_SIGNATURE` under krysskompilering (også med `-ldflags "-s -w"`). Ekstern `strip` må derfor **aldri** kjøres på macOS-binærfilene.
- **Gatekeeper og karanteneflagg (`com.apple.quarantine`):** Installasjon via Lyrions egen utvidelsesbehandler setter normalt ikke karanteneflagg. Hvis ZIP-pakken derimot lastes ned manuelt i Safari/Chrome og pakkes ut i Finder, setter macOS `com.apple.quarantine` på binærfilen. `Daemon.pm` kjører derfor automatisk `/usr/bin/xattr -d com.apple.quarantine <binærfil>` før oppstart på macOS. Ved manuell kjøring fra Terminal kan du eventuelt kjøre `xattr -cr TrmCast`.
- **Apple Developer ID / notarisering** er ikke nødvendig så lenge karanteneflagget er fjernet.

---

## Lydformat og krav til LAME

- `Auto (FLAC 96 kHz)` og `FLAC 48 kHz` krever ingen ekstra dekoder/koder utover standard Lyrion.
- `MP3 48 kHz` krever at `lame` er tilgjengelig for Lyrion (`Slim::Utils::Misc::findbin('lame')`). Uten `lame` vil enheter satt til MP3 være uten lyd. Innstillingssiden varsler automatisk dersom `lame` mangler på serveren.
- Merk på macOS (Apple Silicon): Lyrion søker i sin egen `Bin/`-mappe og standardstier som `/usr/local/bin`. Hvis `lame` er installert via Homebrew i `/opt/homebrew/bin/lame`, bør den lenkes til `/usr/local/bin/lame` eller Lyrions `Bin/`-mappe dersom Lyrion ikke finner den.

---

## Bygging og testing fra kildekode

Tjenesten ligger i `TrmCast/daemon`, selve pluginen i `Plugin/TrmCast`. Fra rotmappen i repoet:

```sh
(cd TrmCast/daemon && go test ./...)
perl TrmCast/test/platform.pl
perl TrmCast/test/plugin.pl
perl TrmCast/test/silence.pl /usr/local/slimserver
python tools/build_lyrion_repo.py
```

Skriptet bygger alle 9 binærfiler, kontrollerer dem mot `TrmCast/Bin.sha256` og pakker `dist/TrmCast-<versjon>.zip`. Kontrollen krever samme Go-versjon som filene er laget med (1.27.5).

---

## Hva som faktisk er prøvd (teststatus for v0.2.2.c12)

**0.2.2.c12 is tested on Linux x86_64 against a real Lyrion 9.1 and simulated Cast devices, and runs on a Raspberry Pi 5 with piCorePlayer.** The player screen from c11 has been used on a real Nest Hub with radio, pause and play. The time of day has been shown there with a test file, not yet with c12 itself.

**0.2.2.c12 er prøvd på Linux x86_64 mot ekte Lyrion 9.1 og simulerte Cast-enheter, og er i drift på en Raspberry Pi 5 med piCorePlayer.** Spillerskjermen fra c11 er brukt på en ekte Nest Hub med radio, pause og spill. Klokkeslettet er vist der med en prøvefil, ikke fra selve c12 ennå.

**0.2.2.c9 er prøvd på Linux x86_64 mot ekte Lyrion 9.1 og simulerte Cast-enheter, ikke på ekte høyttalere.** Den eneste endringen fra c8 er innstillingen nye Cast-rom får i Lyrion.

**0.2.2.c8 er prøvd to steder:**

- **Linux x86_64:** ekte Lyrion 9.1 og simulerte Cast-enheter.
- **Raspberry Pi 5 med piCorePlayer og ekte Cast-høyttalere, med volumet på 0:** nettbrudd i 10 sekunder, 3 minutter og 6 minutter, pause i 30 minutter, omstart av Lyrion under pause, og en gruppe på to høyttalere der begge ble startet på nytt eller falt ut. Musikken startet ikke av seg selv. Volumhopp på en ekte høyttaler er ikke prøvd.

Det som står i tabellen om andre miljøer, gjelder 0.2.2 og 0.2.2.c1. Reglene for når musikk kan starte, står i `ENDRINGER.md`.

Oversikten under skiller tydelig mellom miljøer der **selve binærfilen er startet og testet med oppstart, avspilling, stopp og foreldrevakt**, og miljøer der binærfilen foreløpig bare er krysskompilert og kontrollert statisk.

| Miljø | Binærfil | Oppstart / avspilling / stopp | Status |
|---|---|---|---|
| **Windows 11 (x86_64)** | `trmcast.exe` | **Prøvd live i 0.2.2** (`e2e_binary_test.go` + alle Go-tester) | Kompilert `trmcast.exe` startet mot simulert Lyrion (Slimproto + HTTP) og TLS Cast-mottaker: bekreftet 0 tomgangskoblinger til port `8009`, full lydstrøm byte-for-byte, `STOP` og avslutning ved drept foreldreprosess. |
| **Linux aarch64** | `trmcast-linux-aarch64` | **Prøvd live** på Raspberry Pi 5 / piCorePlayer (Lyrion 9.1.1) | Avspilling på en ekte Cast-enhet, følgeskjerm på en Nest Hub og 0 koblinger til port `8009` i ett minutts tomgang. |
| **Linux x86_64** | `trmcast-linux-x86_64` | **Prøvd live** mot ekte Lyrion 9.1 og simulerte Cast-enheter | 0.2.2.c1: 46 feiltester, 21 tester av følgeskjermen og alle Go-tester bestått. |
| **Linux ARMv7 (`GOARM=7`)** | `trmcast-linux-armv7` | Bare oppstart i emulator (QEMU), ikke kjørt på ekte ARMv7-maskinvare | Krysskompilert (`GOARM=7`), `go vet` + testbinær kompilert, ELF32 `EM_ARM` statisk og `GOARM=7` buildinfo bekreftet. |
| **Linux ARMv6 (`GOARM=6`)** | `trmcast-linux-armv6` | Bare oppstart i emulator (QEMU), ikke kjørt på ekte ARMv6-maskinvare | Krysskompilert (`GOARM=6`), `go vet` + testbinær kompilert, ELF32 `EM_ARM` statisk og `GOARM=6` buildinfo bekreftet. |
| **Linux x86 (`386`)** | `trmcast-linux-x86` | Bare oppstart på 64-bit Linux, ikke kjørt på et ekte 32-bit system | Krysskompilert (`GOARCH=386`), `go vet` + testbinær kompilert, ELF32 `EM_386` statisk bekreftet. |
| **macOS Apple Silicon (`arm64`)** | `trmcast-macos-arm64` | Ikke kjørt på ekte Mac ennå | Krysskompilert, `go vet` + testbinær kompilert, Mach-O 64-bit `ARM64` med innebygd ad-hoc `LC_CODE_SIGNATURE` (`0x1d`) bekreftet. `kqueue`-foreldrevakt kompilert og sjekket. |
| **macOS Intel (`x86_64`)** | `trmcast-macos-x86_64` | Ikke kjørt på ekte Mac ennå | Krysskompilert, `go vet` + testbinær kompilert, Mach-O 64-bit `X86_64` bekreftet. `kqueue`-foreldrevakt kompilert og sjekket. |
| **FreeBSD (`amd64`)** | `trmcast-freebsd-x86_64` | Ikke kjørt på ekte FreeBSD ennå | Krysskompilert, `go vet` + testbinær kompilert, ELF64 `ELFOSABI_FREEBSD` statisk bekreftet. `kqueue`-foreldrevakt kompilert og sjekket. |
