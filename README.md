# RallarMekk

> **Beta (v0.9.0-beta.7).** This is an early public test version. Expect rough edges, and take a backup before you install.

RallarMekk adds new features to Logitech Squeezebox players that run with [Lyrion Music Server](https://lyrion.org/). It consists of ten server plugins and a set of applets for Squeezebox Touch and Squeezebox Duet: tile boards, NRK Radio, full Pocket Casts integration, weather, photo frame, a large alarm screen, rules per player, a Chromecast bridge, and a secure connection home when you travel.

The companion Android app, [RallarMekk Mobil](https://github.com/Heggen28/RallarMekk-Mobil), has its own repository.

RallarMekk is independent open source software. It is not affiliated with, endorsed by or supported by Lyrion, NRK, MET Norway/Yr, Pocket Casts, TIDAL, Spotify, Radio Paradise, Roon, Google or Android Auto. All names and trademarks belong to their owners. Some sources require your own account with the service.

---

## Will it work for me?

**Check this list before you install.** It tells you what is tested, what should work but is not tested, and what does not work.

### Server

| Your Lyrion server | Server plugins | SSH tunnel for use away from home |
| :--- | :--- | :--- |
| **piCorePlayer, Lyrion 9.1** | **Yes, tested** | Yes, but only for experienced users (see below) |
| Debian, Ubuntu, Raspberry Pi OS or other Linux, Lyrion 8.x/9.x | Should work, not tested | **No.** Use a VPN |
| Docker or NAS, Lyrion 8.x/9.x | Should work, not tested | **No.** Use a VPN |
| Windows or macOS, Lyrion 8.x/9.x | Not tested | **No.** Use a VPN |
| Logitech Media Server 7.x | **No** | **No** |

### Players

| Your player | What you get |
| :--- | :--- |
| **Squeezebox Touch** | Everything: server plugins, tile boards, alarm screen, weather, photo frame and night dimming. Tested with firmware 9.0.1 |
| **Squeezebox Duet controller** | Kids lock only, installed manually over SSH. Tested with firmware 9.0.1 |
| **Squeezebox Radio** | Travel tunnel (`Hjemmeforbindelse`), locked travel menu (`RadioApplets/RadioLock`), and Wi-Fi `RadioApplets/ForgetNetwork`, installed manually over SSH. Tested with firmware 9.0.1. Touch tile boards and screensavers do not work on Radio |
| Squeezebox Classic, Boom, Transporter and Duet receiver | Not tested. Audio and menus from the server plugins should work. **The applets do not work** |
| Squeezelite, piCorePlayer players and WiiM | Audio and the rules per player. **The applets do not work**, not even on a piCorePlayer with a touchscreen (Jivelite) |

### Features with extra requirements

| Feature | Also requires |
| :--- | :--- |
| NRK Radio: go back up to 3 hours, or start a programme from the beginning | The **PlayHLS** plugin for Lyrion. Ordinary live radio works without it |
| NRK Radio | Some content may only be available in Norway |
| Pocket Casts, TIDAL, Spotify | Your own account. TIDAL and Spotify also need their own Lyrion plugins. Pocket Casts folders require a Pocket Casts Plus subscription |
| Photo frame | A Google Photos album shared with a link |
| Alarm sounds in `TrmRettigheter` | piCorePlayer, with your own sound files in `/mnt/mmcblk0p2/Vekkerklokkelyder/` |
| Chromecast bridge (`TrmCast`) | Any other Chromecast bridge in Lyrion, such as CastBridge, switched off. MP3 output needs LAME on the server, FLAC does not. Tested on piCorePlayer (Raspberry Pi 5) and 64-bit Linux, and partly on Windows. **Not tested** on a real Mac, FreeBSD or 32-bit system. Google Nest Hub screens can stop responding to Cast until they are restarted. The cause is not known, and TrmCast cannot wake them |
| Applets on the Touch | Lyrion **without** an HTTP password, because the Touch fetches the package from Lyrion |
| Pairing a phone | The tunnel on piCorePlayer, and a home network of the ordinary type (one private IPv4 network, such as `10.0.0.x`) |
| Android app [RallarMekk Mobil](https://github.com/Heggen28/RallarMekk-Mobil) | **Yes, as a beta (`v0.9.0-beta.7`).** It needs Android 8.0 or newer on a 64-bit ARM phone (`arm64-v8a`) |

**Language:** menus and settings are in English and Norwegian. The server pages follow the language set in Lyrion, and the applets follow the language set on the Touch or Duet.

### Kort på norsk

- **Sikrest:** Lyrion 9.1 på piCorePlayer og Squeezebox Touch med fastvare 9.0.1. Det er dette RallarMekk er prøvd på.
- **Annen Linux, Docker, NAS, Windows og macOS:** utvidelsene kan virke, men er ikke prøvd. SSH-tunnelen virker ikke der. Bruk VPN.
- **Fliser, vekkerskjerm og skjermsparere** virker bare på Squeezebox Touch, ikke på Radio eller Jivelite.
- **Spole bakover i NRK direkte** krever utvidelsen PlayHLS.
- **Pocket Casts (`2.2.10`):** full støtte for søk, Oppdag (med norske overskrifter), podkastsider, alle episoder med sortering og søk, Up Next-kø, spilt/uspilt, stjerne, arkiv, episodetekst, kapitler, Plus-mapper, smarte filtre, stjernemerkede og lyttehistorikk.
- **Mobilappen** finnes som beta (`v0.9.0-beta.7`) i sitt eget repo, [RallarMekk-Mobil](https://github.com/Heggen28/RallarMekk-Mobil).

### Before you report a problem

Find your server and player in the tables above. If the combination is listed as tested, open an [issue](https://github.com/Heggen28/RallarMekk/issues) and include:

1. Lyrion version and where it runs (**Settings → Information**)
2. Player model and firmware
3. Which RallarMekk plugin or applet it is about
4. What you did, what happened, and the lines about it in the Lyrion log (`server.log`)

Remove addresses, user names and passwords from the log first. Reports about untested combinations are also welcome, but they may not be fixed.

---

## Read this before you install

- **The Touch applets change the system on your Squeezebox Touch.** The installer replaces applets, can change the screensaver settings and restarts the player. It checks available free space and saves a backup on the Touch first.
- **The tunnel setup changes the system on piCorePlayer.** It adds system users, SSH keys, a root-owned helper script and settings for a separate `sshd`. Use it only if you understand and want this. The other plugins do not need it.
- **Anyone who can reach Lyrion on port 9000 has full control of Lyrion.** Lyrion treats your home network as trusted, and so does RallarMekk. Never forward port 9000 or 3483 in your router, and keep guests and untrusted devices on a separate network.
- **Keep a backup** of your Lyrion settings and, on piCorePlayer, of the SD card.

See [SECURITY.md](SECURITY.md) for the security design, and for what to do if a phone or a Touch is lost.

---

## Install the server plugins

1. Open **Lyrion Settings → Manage Plugins**.
2. Add this address under **Additional Repositories** and save:

   ```text
   https://github.com/Heggen28/RallarMekk/releases/latest/download/repo.xml
   ```

3. Select the RallarMekk plugins you want, and restart Lyrion when asked.

Each plugin works on its own. If you switch one off, the others keep working, and its tiles and menu items disappear.

| Plugin | Name in Lyrion | What it does |
| :--- | :--- | :--- |
| `TrmTouchBoard` (`2.2.6`) | RallarMekk Touch Board | Tile boards and profiles per Touch, a board designer in the browser, a web remote, and the Touch applets (`0.9.0-beta.7`) for the Applet Installer |
| `TrmNrkRadio` (`2.2.10`) | RallarMekk NRK Radio | Live channels with live song/artist info and persistent programme art, podcasts, series and search. 3-hour live timeshift with the PlayHLS plugin |
| `TrmPocketCasts` (`2.2.10`) | RallarMekk Pocket Casts | Full Pocket Casts client per account: search, Discover, podcast pages & subscribe/unsubscribe, full episode archives, Up Next queue, episode status, show notes, chapters, Plus folders, smart filters, starred & history, and two-way sync |
| `TrmRettigheter` | RallarMekk Permissions | Rules per player: volume limits by day and night, allowed hours, menu lock and alarm sounds |
| `TrmVekker` | RallarMekk Alarm Restore | Puts back the music that was playing before the alarm |
| `YrVaer` | RallarMekk Weather | Weather forecast for the Touch screensaver, stored on the server |
| `TrmCast` (`0.2.2.c13`) | RallarMekk Cast Bridge | Plays from Lyrion to Chromecast, Nest and Google TV devices, with a follow player screen (pause/play, radio clock, and Cast speaker group support). The [TrmCast notes](TrmCast/README.md) (in Norwegian) list which systems it has been tested on |
| `Bilderamme` | RallarMekk Photo Frame | Photos from shared Google Photos albums for the Touch screensaver |
| `TrmMobilServer` (`1.1.0`) | RallarMekk Mobile Server | QR pairing, SSH keys and optional tunnel isolation for RallarMekk Mobil. The tunnel requires piCorePlayer |
| `TrmHjemmeforbindelse` (`1.1.0`) | RallarMekk Home Connection | Status, key blocking and per-player/network/group tunnel isolation (`AccessGuard`) for Touch and Radio players connecting home. Requires piCorePlayer |

Folder names and internal names start with `Trm`. They are kept as they are so that settings and paired devices survive updates.

---

## Pocket Casts in RallarMekk (`TrmPocketCasts 2.2.10`)

Pocket Casts works consistently across **Lyrion OPML menus**, **Squeezebox Touch (`TrmApp`)**, and **[RallarMekk Mobil](https://github.com/Heggen28/RallarMekk-Mobil)** (`v0.9.0-beta.7`):

- **Search & Discover:** Global search for both podcasts and episodes, plus Discover sections (popular, trending, featured, curated lists, personal recommendations, and categories) with region selection and localized English/Norwegian headings.
- **Podcast pages & full episode archives:** Descriptions, author, artwork, subscription status, and subscribe/unsubscribe (with confirmation). Browse all episodes in pages without the old 40/80 item caps, sort (newest, oldest, shortest, longest, title), search within a podcast, and play older archive episodes directly.
- **Up Next & episode actions:** Play next, play last, remove, reorder, and clear Up Next (with confirmation). Mark any episode played or unplayed, star/unstar, and archive/unarchive (with a show/hide archived toggle).
- **Show notes & chapters:** Cleaned show notes (with clickable timestamps and links in RallarMekk Mobil, and concise summaries on Touch) plus chapter lists with direct jump-to-chapter via seek.
- **Library (Folders, Filters, Starred & History):**
  - **Plus-gated folders:** Automatically checks account subscription status and displays podcast folders (browse, create, rename, move podcasts, delete) only when Pocket Casts Plus is active.
  - **Smart filters & manual playlists:** Evaluates smart filters with non-blocking batched podcast scanning and shows a clear *"Limited list (X of Y podcasts checked)"* notice when a large subscription list hits the scan budget. Filters that require the phone-only *"Downloaded"* rule display a clear notice explaining that offline downloads are not available in Lyrion.
  - **Starred episodes & listening history:** Dedicated lists with direct playback and podcast lookup.
- **Not included in `v0.9.0-beta.7`:** Bookmarks, Cloud Files (Files), and `scope=mobile` login are deferred. Offline downloads, playback speed, trim silence, volume boost, ratings, account edits, and AI features are intentionally excluded.

---

## Install on a Squeezebox Touch

You need **RallarMekk Touch Board** (`2.2.6`) on the server. SSH is not needed.

1. On the Touch, open **Settings → Advanced → Applet Installer**.
2. Choose **RallarMekk** (`0.9.0-beta.7`), then **Install**. The Touch restarts.
3. The package then sets itself up, and the Touch restarts once more.

**Free-space check (`oppsett.sh` / `verktoy/inst.sh`):** Before writing backups or unpacking applets, the Touch installer verifies available free flash space using BusyBox/POSIX-safe parsing so installation aborts cleanly instead of leaving a half-written setup if storage is low.

**Roon on the same network:** the Applet Installer can fail to open the first time, because it also asks the Roon server. For the first install:

1. In Roon, open **Settings → Setup** and switch off Squeezebox support. Squeezebox players cannot play from Roon while it is off.
2. Restart the Touch, and install RallarMekk as described above.
3. Switch Squeezebox support on again in Roon.

If you cannot change Roon, restart the Touch and open the Applet Installer within about 30 seconds instead. Neither method has been tested yet. The install itself has been tested with the connection to Roon blocked. After RallarMekk is installed, the Applet Installer works with Roon switched on.

*Norsk: Har du Roon, slår du av Squeezebox-støtten i Roon (Settings → Setup), starter Touch-en på nytt, installerer RallarMekk og slår støtten på igjen.*

The setup saves the old applets and settings in `/etc/squeezeplay/for-trm-<date>` and keeps your own fixed tiles. On a Touch without RallarMekk from before, it also selects the RallarMekk screensavers.

**Update:** choose RallarMekk again in the Applet Installer.

**Remove:** choose **Remove** in the Applet Installer. After the restart, the Touch asks whether the tiles, weather, photo frame, alarm screen and night dimming should be removed as well. The backups stay on the Touch.

The Touch downloads the package from your own Lyrion server over HTTP, because its software cannot use HTTPS. This does not work if Lyrion is protected with an HTTP password.

| Applet | What it does |
| :--- | :--- |
| `TileFavorites` | Tile boards in 4×2, 3×2 or 2×2, with cover art for what you are listening to |
| `TrmApp` | Player screen with a two-step scrubber and undo, full NRK Radio and Pocket Casts menus, and switching to Roon |
| `Vekkerskjerm` | Alarm screen with large Snooze and Off buttons |
| `Nattsenking` | Lower brightness at night, with normal brightness when you touch the screen |
| `YrWeather` | Screensaver with clock and weather forecast |
| `Bilderamme` | Screensaver with photos and a small clock |
| `MineFunksjoner` | One menu for all of the above, under Settings |
| `Hjemmeforbindelse` | The travel tunnel for Touch and Radio. Not part of the Applet Installer package, because it needs keys and addresses for your own home |
| `DuetApplets/KidsLock` | Kids lock for the Squeezebox Duet controller. Installed manually |
| `RadioApplets/RadioLock` | Locked travel home menu with 6 presets and 24-hour clock for Squeezebox Radio. Installed manually |
| `RadioApplets/ForgetNetwork` | Adds "Forget Network" / "Glem nettverk" (single or all saved Wi-Fi networks) to Squeezebox Radio without factory reset. Installed manually |

---

## Use away from home (optional)

> **For experienced users, and only on piCorePlayer.** This repository has no installer for the separate tunnel `sshd`. You must set it up yourself from the template before you run the script below, and forward one port in your router. If this is new to you, use a VPN such as WireGuard or Tailscale.

Phones and travelling Touch players reach Lyrion through an SSH tunnel to a separate `sshd` on piCorePlayer. Each phone gets its own locked user and key, and you can block one device without affecting the others.

`verktoy/legg-inn-mobil.py` sets up the mobile part on piCorePlayer. Run the offline check first. It does not contact the server:

```bash
python verktoy/legg-inn-mobil.py --sjekk
```

Then set the address and key for your own server, and run it when nothing is playing:

```bash
export TRM_PI_HOST=<address-of-your-server>
export TRM_PI_SSH_KEY=~/.ssh/id_ed25519
python verktoy/legg-inn-mobil.py
```

`Hjemmeforbindelse/system/tunnel_sshd_config.mal` is the template for the tunnel `sshd`. On servers other than piCorePlayer, use a VPN such as WireGuard or Tailscale instead.

---

## Build from source

You need Python 3.10 or newer, and Go 1.27.5 for the Chromecast bridge. This builds the plugins and `repo.xml`:

```bash
python tools/build_lyrion_repo.py
```

The results are placed in `dist/`. To draw the tile images again, install Pillow and run:

```bash
python verktoy/lag-glasskort.py
python verktoy/lag-rp-kort.py
python verktoy/lag-pluginikoner.py plugin
python verktoy/kopier-kort.py
```

The tile images are drawn by these scripts. They use text and neutral symbols, not the logos of the services.

---

## Credits and data sources

- Weather data from [MET Norway](https://api.met.no/), licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
- Place search from [OpenStreetMap Nominatim](https://nominatim.openstreetmap.org/), © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright) (ODbL).
- Built on [Lyrion Music Server](https://github.com/LMS-Community/slimserver), SqueezePlay and [piCorePlayer](https://www.picoreplayer.org/).

## License

[GNU General Public License v3.0](LICENSE).
