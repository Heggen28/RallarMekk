# Security Policy & Architecture (`SECURITY.md`)

**RallarMekk** and **RallarMekk Mobil** are designed to let Squeezebox hardware and mobile devices connect home over zero-VPN SSH tunnels without exposing Lyrion Music Server (`:9000` / `:3483`) directly to the public internet.

> **Disclaimer:** RallarMekk is an independent community project provided under **GPL-3.0**. Review the threat model and trust boundaries below before exposing an SSH port on your home router.

---

## 1. Zero-VPN SSH Boundary

* **No Lyrion Ports on the Internet:** Router port-forwarding targets only a dedicated, isolated OpenSSH daemon (`tunnel-sshd`, default LAN port `2222` configurable to any non-standard WAN port). Lyrion HTTP/JSON-RPC (`9000`) and SlimProto (`3483`) remain bound inside the home LAN / loopback.
* **Key-Only Authentication, Zero Shell Access:**
  * `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `PermitRootLogin no`.
  * `DisableForwarding yes` globally, `AllowStreamLocalForwarding no` (blocks Unix-socket forwarding), `PermitTTY no`, and `ForceCommand /bin/false`.
  * Only explicit `Match` blocks enable local TCP forwarding, strictly constrained via `AllowTcpForwarding local` (remote `-R` forwarding disabled) and `PermitOpen 127.0.0.1:9000 127.0.0.1:3483`.
  * Per-source connection/rate limits (`MaxAuthTries 3`, `MaxSessions 8`, `PerSourceMaxStartups`, `PerSourcePenalties` on OpenSSH >= 9.8).
* **Strict Isolation Between Hardware & Mobile Tracks:**
  * **Track A (`touchtunnel`):** Dedicated user for travelling Squeezebox Touch (`fab4`) units using Dropbear client keys stored in `authorized_keys`, managed exclusively by `TrmHjemmeforbindelse` via the root-locked helper `/usr/local/sbin/trm-tunnel-nokkel.sh`.
  * **Track B (`trmmob<N>`):** Dedicated per-device system user in group `trmtunnel` with a separate root-owned `AuthorizedKeysFile` (`trm_keys/%u`) carrying `restrict,port-forwarding,permitopen="127.0.0.1:9000"` (plus `:3483` only when SlimProto audio playback is granted).

---

## 2. Built-In Controls

The server plugins, SqueezePlay helpers and Android app include these controls:

* **Home-LAN-Only Onboarding & Admin Controls (`TrmMobilServer` & `TrmHjemmeforbindelse`):**
  * State-changing operations and `/register` require `POST`, a direct peer IP inside the home `/24` LAN subnet derived from `lan_host` (loopback `127.0.0.1` tunneled requests are rejected), `Host` / `Origin` / `Sec-Fetch-Site` DNS-rebinding guards, per-session CSRF tokens, global + per-IP rate limiting, and a mandatory **Admin PIN (`PBKDF2-HMAC-SHA256`, 60,000 iterations, 8+ characters)** when LMS has no global HTTP password set.
  * Pairing uses 128-bit single-use tokens with a 5-minute TTL and 3-attempt lockout. Revoked virtual MACs cannot silently re-pair until explicitly unblocked or deleted by the admin.
* **Privilege Separation on the LMS Host:**
  * `TrmMobilServer` and `TrmHjemmeforbindelse` shell out only to `/usr/local/sbin/trm-tunnel-nokkel.sh` using argument-list `system()` calls (never shell interpolation). The helper validates `trmmob<N>`, MAC addresses, and Ed25519 keys against strict regexes, rejects symlinks, uses `mktemp` inside a root-owned directory with atomic `mv`, and serializes `filetool.sh` SD-card backups under `flock`.
* **Android Keystore & Transport Verification (`RallarMekk Mobil`):**
  * Each phone's Ed25519 SSH keypair is generated on-device and encrypted at rest using **AES-256-GCM backed by `AndroidKeyStore`** inside `noBackupFilesDir`.
  * Remote SSH sessions pin the server's Ed25519 host key on byte level (`StrictHostKeyChecking=yes`). Before routing in clear over a `DirectLan` Wi-Fi connection, `SshTunnelManager` verifies **both** the server's `serverUuid` and the pinned Ed25519 SSH host key on `lanHost:lanSshPort`.
  * `usesCleartextTraffic` is disabled globally; only loopback `127.0.0.1` is permitted via `network_security_config.xml`.
* **`LocalRouter` Isolation (`127.0.0.1:9000` & `:3483`):**
  * Loopback HTTP requests require a per-process 128-bit `X-TRM-Router-Token` verified in constant time (`MessageDigest.isEqual`) and stripped before forwarding upstream.
  * The exception for the isolated `:squeezelite` audio process (`/stream.*`) is locked to `?player=<device-virtual-mac>` while the local player is active, and immediately calls `shutdownOutput()` on the upstream socket to prevent HTTP request smuggling.
* **SSRF-Hardened Artwork & Privacy Guards (`ArtworkContentProvider` & `LyrionArtwork`):**
  * Exported artwork URIs are gated by a per-install 32-byte HMAC-SHA256 token and a strict local path allowlist (`/music/*/cover*`, `/imageproxy/*`).
  * External artwork fetches disable auto-redirects, validate every hop against private/loopback/CGNAT/IPv6-ULA DNS resolutions, never forward `X-TRM-Router-Token` after a redirect, and enforce a 10 MB size limit.
  * Lock-screen Quick Settings tiles mask track titles while the phone is locked (`KeyguardManager.isDeviceLocked`).
* **Travelling Squeezebox Touch Protection (`hjem.sh`):**
  * `hjem.sh` stops both the incoming port-22 Dropbear SSH daemon (`lukk_ssh_ute`) and any Community Firmware 9.0.x port-23 `telnetd` listener by default on boot and whenever leaving the verified home LAN without interrupting the outbound tunnel, re-enabling port 22 only on verified home Ed25519 reachability (never re-opening unencrypted Telnet; always set a strong non-default `root` password on Touch units as defense-in-depth).

---

## 3. Trust Boundary & Revoking a Lost Device

### Important Trust Boundary
**Any device with access to Lyrion HTTP/JSON-RPC (`:9000`) has full administrative control over Lyrion Music Server.** In hardened production setups:
1. Never forward Lyrion `:9000` or `:3483` on your router; only forward the dedicated OpenSSH tunnel port.
2. Keep untrusted IoT devices and guest Wi-Fi isolated from the Lyrion host (VLAN / guest network isolation) so untrusted LAN peers cannot reach LMS or trigger local pairing.
3. Restrict `/etc/sudoers.d/` on your LMS host strictly to `/usr/local/sbin/trm-tunnel-nokkel.sh` (avoid leaving `tc ALL=NOPASSWD: ALL` enabled if you want strict privilege isolation between the LMS process and `root`).

### Immediate Revocation on Lost or Stolen Devices
If a paired phone, PC, or Squeezebox Touch is lost or compromised:
* **Mobile / PC (`trmmob<N>`):** Open *Lyrion Settings → Advanced → RallarMekk Mobile Server* from a device on your home LAN and click **Revoke / Block** (or **Delete**). This immediately comments/removes the SSH key (`#SPERRET`) and kills any active tunnel sessions owned by that user.
* **Squeezebox Touch (`touchtunnel`):** Open *Lyrion Settings → Advanced → RallarMekk Home Connection* from home LAN and click **Block**. This comments out the device's key in `authorized_keys` and terminates its active `touchtunnel` forwarding session immediately.

---

## 4. Reporting a Vulnerability

Please do **not** open public GitHub issues for security vulnerabilities. Report vulnerabilities privately through **GitHub Security Advisories / Private Vulnerability Reporting** on the repository.
