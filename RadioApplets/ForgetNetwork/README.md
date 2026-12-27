# ForgetNetwork (v1.0.1) — Squeezebox Radio Applet

Standalone SqueezePlay applet for Squeezebox Radio (Community Firmware 8/9 and Logitech 7.x) that adds **Forget Network** / **Glem nettverk** both:
- under **Settings → Advanced → Networking** (*Innstillinger → Avansert → Nettverk*), and
- directly at the bottom of the **Wireless Networks** scan list (`SetupNetworking`, right below *Search for my network* / *Søk etter mitt nettverk*), so saved travel/hotel networks can also be removed in front of `RadioLock` without unlocking the menu.

## Features
- Lists all saved Wi-Fi networks (including networks currently out of range) and marks the currently active network.
- Lets you forget a single saved Wi-Fi network or **Forget all saved networks** (*Glem alle lagrede nettverk*).
- Shows a confirmation screen with *Cancel* selected by default to prevent accidental removal.
- Cleanly removes stored network entries from:
  1. `wpa_supplicant` (`/etc/wpa_supplicant.conf` via `REMOVE_NETWORK` + `SAVE_CONFIG`),
  2. `/etc/network/interfaces` (`auto eth1=<ssid>` and `iface <ssid>` blocks, keeping `lo`, `eth0` and `mapping eth1`), and
  3. `/etc/wifi-last` (used by Custom Wi-Fi Package's `wifi-unhold.sh`).
- Clears cached `SetupNetworking` scan IDs for forgotten networks so re-selecting a network immediately prompts for a new password.
- Bilingual UI: English (`EN`) and Norwegian (`NO`).

## Installation
Copy `ForgetNetworkMeta.lua`, `ForgetNetworkApplet.lua`, and `strings.txt` to:
```sh
/etc/squeezeplay/userpath/applets/ForgetNetwork/
```
Then run `sync` and reboot cleanly:
```sh
sync && /sbin/reboot
```

## Uninstall
```sh
rm -rf /etc/squeezeplay/userpath/applets/ForgetNetwork && sync && /sbin/reboot
```

---

## Kort norsk oppsummering
Frittstående applet i `/etc/squeezeplay/userpath/applets/ForgetNetwork/` som legger inn **«Glem nettverk»** (inkludert **«Glem alle lagrede nettverk»**) både i *Innstillinger → Avansert → Nettverk* og nederst inne i *Trådløse nettverk* (foran `RadioLock`, uten å låse opp menyen). Rører ingen systemfiler og kolliderer verken med `Custom Wi-Fi Package`, `RadioLock` eller `Standalone`-pakken.
