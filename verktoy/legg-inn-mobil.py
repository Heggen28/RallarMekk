# -*- coding: utf-8 -*-
"""
Legger inn og verifiserer TRM Mobilserver (uavhengig mobil/QR-plugin)
samt oppdatert TrmTouchBoard fjernkontroll på Lyrion-serveren (Pi).
TrmHjemmeforbindelse (for husets Touch-er / touchtunnel) røres ALDRI.

Bruk:
  python legg-inn-mobil.py --sjekk     -> lokal tørrkjøring uten nettverkskontakt
  python legg-inn-mobil.py --torr      -> alias for --sjekk
  python legg-inn-mobil.py             -> ruller ut TrmMobilServer + TrmTouchBoard med backup/tilbakerulling
  python legg-inn-mobil.py tilbake     -> slår av og fjerner TrmMobilServer (rører ikke TrmHjemmeforbindelse)

Avbryter hvis noen spiller. Svarer ikke alle kommandoer etter omstart, rulles endringen tilbake.
"""
import io
import json
import os
import pathlib
import re
import shlex
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.request

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

PI = os.environ.get("TRM_PI_HOST", "").strip()
_ENV_KEY = os.environ.get("TRM_PI_SSH_KEY", "").strip()
_DEF_KEY = pathlib.Path.home() / ".ssh" / "id_ed25519"
KEY = _ENV_KEY or str(_DEF_KEY)

ROOT = pathlib.Path(__file__).resolve().parent.parent
KILDE_MOBIL = ROOT / "Plugin" / "TrmMobilServer"
KILDE_BOARD = ROOT / "Plugin" / "TrmTouchBoard"
HJEM_CONF = ROOT / "Hjemmeforbindelse" / "lokalt" / "hjem.conf"
NAVN = "TrmMobilServer"
BOARD_NAVN = "TrmTouchBoard"

D = "/mnt/mmcblk0p2/tce/slimserver/Cache/InstalledPlugins/Plugins"
SP = "/mnt/mmcblk0p2/tce/slimserver/prefs/plugin/state.prefs"
ROTSKRIPT_DEST = "/usr/local/sbin/trm-tunnel-nokkel.sh"
TRM_KEYS_DIR = "/usr/local/etc/ssh/tunnel/trm_keys"
DEFAULT_TUNNEL_SSHD_CONF = "/usr/local/etc/ssh/tunnel/sshd_config"

STOPP = "sudo /usr/local/etc/init.d/slimserver stop >/dev/null 2>&1; sleep 2"
START = "sudo /usr/local/etc/init.d/slimserver start >/dev/null 2>&1 </dev/null"
SETT = (
    f'sett() {{ if grep -q "^$1:" {SP}; then sudo sed -i "s/^$1:.*/$1: $2/" {SP}; '
    f'else echo "$1: $2" | sudo tee -a {SP} >/dev/null; fi; sudo chown tc:staff {SP}; }}'
)

FASE1_REQUIRED = [
    "Plugin.pm",
    "Settings.pm",
    "install.xml",
    "strings.txt",
    "trm-tunnel-nokkel.sh",
    "HTML/EN/plugins/TrmMobilServer/settings/basic.html",
]

FASE2_FILES = [
    "Plugin.pm",
    "Settings.pm",
    "install.xml",
    "strings.txt",
    "HTML/EN/plugins/TrmTouchBoard/html/layout.html",
    "HTML/EN/plugins/TrmTouchBoard/html/fjern.html",
    "HTML/EN/plugins/TrmTouchBoard/settings/basic.html",
]

FILETOOL_FIXED_ENTRIES = [
    "usr/local/etc/ssh/tunnel",
    "usr/local/sbin/trm-tunnel-nokkel.sh",
    "etc/passwd",
    "etc/group",
    "etc/shadow",
]


def _require_pi():
    if not PI:
        raise RuntimeError("Sett miljøvariabelen TRM_PI_HOST før nettverkskjøring mot Pi.")


def rpc(cmd, t=6):
    _require_pi()
    r = urllib.request.Request(
        f"http://{PI}:9000/jsonrpc.js",
        data=json.dumps({"id": 1, "method": "slim.request", "params": ["", cmd]}).encode(),
        headers={"Content-Type": "application/json"},
    )
    return json.loads(urllib.request.urlopen(r, timeout=t).read())["result"]


def ssh(cmd, stdin=None, t=120):
    _require_pi()
    return subprocess.run(
        ["ssh", "-i", KEY, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", f"tc@{PI}", cmd],
        input=stdin,
        capture_output=True,
        timeout=t,
    )


def _check_lf_and_bom(path: pathlib.Path):
    data = path.read_bytes()
    if data.startswith(b"\xef\xbb\xbf"):
        raise ValueError(f"UTF-8 BOM funnet i {path}")
    if b"\r" in data:
        raise ValueError(f"CRLF (\\r) funnet i {path}")


def validate_local_files():
    if not KILDE_MOBIL.is_dir():
        raise FileNotFoundError(f"Mangler mappe: {KILDE_MOBIL}")
    for rel in FASE1_REQUIRED:
        f = KILDE_MOBIL / rel
        if not f.is_file():
            raise FileNotFoundError(f"Mangler TrmMobilServer-fil: {f}")
    for f in sorted(KILDE_MOBIL.rglob("*")):
        if f.is_file() and f.suffix != ".png":
            _check_lf_and_bom(f)

    sh_text = (KILDE_MOBIL / "trm-tunnel-nokkel.sh").read_text(encoding="utf-8")
    if not sh_text.startswith("#!/bin/sh\n"):
        raise ValueError("trm-tunnel-nokkel.sh må starte med #!/bin/sh")
    for sub in ("opprett)", "sperr)", "tillat)", "modus)", "slett)", "touch-sperr)", "touch-tillat)"):
        if sub not in sh_text:
            raise ValueError(f"trm-tunnel-nokkel.sh mangler underkommando {sub}")

    for rel in FASE2_FILES:
        f = KILDE_BOARD / rel
        if not f.is_file():
            raise FileNotFoundError(f"Mangler Fase 2-fil: {f}")
        _check_lf_and_bom(f)


def build_packages():
    buf_f1 = io.BytesIO()
    with tarfile.open(fileobj=buf_f1, mode="w") as tar:
        tar.add(
            str(KILDE_MOBIL),
            arcname=NAVN,
            filter=lambda t: (
                setattr(
                    t,
                    "mode",
                    0o755 if (t.isdir() or t.name.endswith("trm-tunnel-nokkel.sh")) else 0o644,
                ),
                t,
            )[1],
        )

    buf_f2 = io.BytesIO()
    with tarfile.open(fileobj=buf_f2, mode="w") as tar:
        for rel in FASE2_FILES:
            f = KILDE_BOARD / rel
            tar.add(
                str(f),
                arcname=f"{BOARD_NAVN}/{rel}",
                filter=lambda t: (setattr(t, "mode", 0o755 if t.isdir() else 0o644), t)[1],
            )
    return buf_f1.getvalue(), buf_f2.getvalue()


def parse_hjem_conf(text: str):
    vals = {}
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip()
        if len(v) >= 2 and ((v[0] == '"' and v[-1] == '"') or (v[0] == "'" and v[-1] == "'")):
            v = v[1:-1]
        vals[k] = v

    ute = [x.strip() for x in re.split(r"[\s,;]+", vals.get("UTE", "")) if x.strip()]
    lan = vals.get("LAN", "").strip()
    lan_host = ""
    lan_ssh_port = None
    if ":" in lan:
        h, p = lan.rsplit(":", 1)
        lan_host = h.strip()
        if p.strip().isdigit():
            lan_ssh_port = int(p.strip())
    elif lan:
        lan_host = lan
    return {
        "ute": ute,
        "lan_host": lan_host,
        "lan_ssh_port": lan_ssh_port,
        "server_key": vals.get("SERVERNOKKEL", "").strip(),
    }


def _append_token_before_comment(prefix: str, body: str, token: str):
    code_part, sep, comment_part = body.partition("#")
    tokens = code_part.split()
    had_token = token in tokens
    if not had_token:
        code_trimmed = code_part.rstrip()
        new_code = f"{code_trimmed} {token}" if code_trimmed else token
    else:
        new_code = code_part.rstrip()
    if sep:
        rebuilt = f"{prefix}{new_code} {sep}{comment_part}".rstrip()
    else:
        rebuilt = f"{prefix}{new_code}".rstrip()
    return rebuilt, tokens


def _remove_token_before_comment(prefix: str, body: str, token: str):
    code_part, sep, comment_part = body.partition("#")
    tokens = [t for t in code_part.split() if t != token]
    new_code = " ".join(tokens)
    if sep:
        rebuilt = f"{prefix}{new_code} {sep}{comment_part}".rstrip() if new_code else f"{prefix}{sep}{comment_part}".rstrip()
    else:
        rebuilt = f"{prefix}{new_code}".rstrip()
    return rebuilt


def strip_trm_from_sshd_config_text(orig_text: str) -> str:
    """
    Fjerner 'trmmob*' fra global AllowUsers, 'trmtunnel' fra global AllowGroups
    og hele 'Match Group trmtunnel'-blokken idempotent (bevarer #‑kommentarer og touchtunnel).
    """
    lines = orig_text.splitlines()
    match_re = re.compile(r"^\s*Match\b", re.IGNORECASE)
    allow_users_re = re.compile(r"^(\s*AllowUsers\s+)(.+)$", re.IGNORECASE)
    allow_groups_re = re.compile(r"^(\s*AllowGroups\s+)(.+)$", re.IGNORECASE)
    match_trm_re = re.compile(r"^\s*Match\s+Group\s+trmtunnel\b", re.IGNORECASE)

    first_match_idx = len(lines)
    for idx, line in enumerate(lines):
        if match_re.match(line):
            first_match_idx = idx
            break

    new_lines = list(lines)
    for idx in range(first_match_idx):
        line = new_lines[idx]
        if line.lstrip().startswith("#"):
            continue
        m_u = allow_users_re.match(line)
        if m_u:
            new_lines[idx] = _remove_token_before_comment(m_u.group(1), m_u.group(2), "trmmob*")
        m_g = allow_groups_re.match(line)
        if m_g:
            new_lines[idx] = _remove_token_before_comment(m_g.group(1), m_g.group(2), "trmtunnel")

    out_lines = []
    i = 0
    while i < len(new_lines):
        if match_trm_re.match(new_lines[i]):
            i += 1
            while i < len(new_lines) and not match_re.match(new_lines[i]):
                i += 1
            continue
        out_lines.append(new_lines[i])
        i += 1

    while out_lines and out_lines[-1].strip() == "":
        out_lines.pop()
    return ("\n".join(out_lines) + "\n") if out_lines else ""


def update_sshd_config_text(orig_text: str):
    """
    Inspiserer og oppdaterer tunnel-sshd_config idempotent:
    1) Krever minst én global AllowUsers eller AllowGroups OVER første Match-linje,
       og legger til 'trmmob*' / 'trmtunnel' FØR eventuell '#'-kommentar.
    2) Oppretter eller oppdaterer 'Match Group trmtunnel'-blokken med låste
       forwarding/StreamLocal/PermitOpen/TTY/AuthorizedKeysFile-regler.
    Returnerer (ny_tekst, sammendrag_dict).
    """
    lines = orig_text.splitlines()
    match_re = re.compile(r"^\s*Match\b", re.IGNORECASE)
    allow_users_re = re.compile(r"^(\s*AllowUsers\s+)(.+)$", re.IGNORECASE)
    allow_groups_re = re.compile(r"^(\s*AllowGroups\s+)(.+)$", re.IGNORECASE)
    match_trm_re = re.compile(r"^\s*Match\s+Group\s+trmtunnel\b", re.IGNORECASE)

    first_match_idx = len(lines)
    for idx, line in enumerate(lines):
        if match_re.match(line):
            first_match_idx = idx
            break

    found_allow_users = []
    found_allow_groups = []
    new_lines = list(lines)

    for idx in range(first_match_idx):
        line = new_lines[idx]
        if line.lstrip().startswith("#"):
            continue
        m_u = allow_users_re.match(line)
        if m_u:
            rebuilt, tokens = _append_token_before_comment(m_u.group(1), m_u.group(2), "trmmob*")
            found_allow_users.append(line.strip())
            new_lines[idx] = rebuilt
        m_g = allow_groups_re.match(line)
        if m_g:
            rebuilt, tokens = _append_token_before_comment(m_g.group(1), m_g.group(2), "trmtunnel")
            found_allow_groups.append(line.strip())
            new_lines[idx] = rebuilt

    if not found_allow_users and not found_allow_groups:
        raise ValueError(
            "Tunnel sshd_config mangler både global AllowUsers og AllowGroups over første Match-linje – "
            "avbryter for å ikke åpne tunnelporten for systembrukere."
        )

    desired_block = [
        "Match Group trmtunnel",
        "    DisableForwarding no",
        "    AllowTcpForwarding local",
        "    AllowStreamLocalForwarding no",
        "    PermitTunnel no",
        "    GatewayPorts no",
        "    PermitTTY no",
        "    X11Forwarding no",
        "    AllowAgentForwarding no",
        "    AuthenticationMethods publickey",
        "    ForceCommand /bin/false",
        "    MaxSessions 8",
        "    PermitOpen 127.0.0.1:9000 127.0.0.1:3483",
        f"    AuthorizedKeysFile {TRM_KEYS_DIR}/%u",
    ]

    block_start = None
    block_end = len(new_lines)
    for idx, line in enumerate(new_lines):
        if match_trm_re.match(line):
            block_start = idx
            for j in range(idx + 1, len(new_lines)):
                if match_re.match(new_lines[j]):
                    block_end = j
                    break
            break

    if block_start is not None:
        new_lines = new_lines[:block_start] + desired_block + new_lines[block_end:]
    else:
        if new_lines and new_lines[-1].strip() != "":
            new_lines.append("")
        new_lines.extend(desired_block)

    updated = "\n".join(new_lines) + "\n"
    info = {
        "first_match_line": first_match_idx + 1 if first_match_idx < len(lines) else None,
        "allow_users_before": found_allow_users,
        "allow_groups_before": found_allow_groups,
        "had_match_trmtunnel": block_start is not None,
    }
    return updated, info


def run_dry_check():
    print("Kjører lokal tørrkjøring (--sjekk) uten nettverkskontakt...", flush=True)
    validate_local_files()
    tar_f1, tar_f2 = build_packages()

    with tarfile.open(fileobj=io.BytesIO(tar_f1), mode="r") as t1:
        m1 = t1.getnames()
    with tarfile.open(fileobj=io.BytesIO(tar_f2), mode="r") as t2:
        m2 = t2.getnames()

    assert any(x.startswith("TrmMobilServer/") for x in m1)
    sample_sshd = (
        "Port 2222\n"
        "AllowUsers touchtunnel # Touch\n"
        "Match User touchtunnel\n"
        "    PermitTTY no\n"
    )
    updated_sshd, _ = update_sshd_config_text(sample_sshd)
    assert "AllowUsers touchtunnel trmmob* # Touch" in updated_sshd
    assert updated_sshd.index("AllowUsers touchtunnel trmmob*") < updated_sshd.index("Match User touchtunnel")
    assert "AllowStreamLocalForwarding no" in updated_sshd
    assert "DisableForwarding no" in updated_sshd
    assert "AuthenticationMethods publickey" in updated_sshd
    assert "ForceCommand /bin/false" in updated_sshd
    assert "MaxSessions 8" in updated_sshd
    assert "PermitOpen 127.0.0.1:9000 127.0.0.1:3483" in updated_sshd
    assert "AuthorizedKeysFile /usr/local/etc/ssh/tunnel/trm_keys/%u" in updated_sshd
    updated_sshd2, _ = update_sshd_config_text(updated_sshd)
    assert updated_sshd == updated_sshd2

    stripped = strip_trm_from_sshd_config_text(updated_sshd)
    assert stripped == sample_sshd

    try:
        update_sshd_config_text("Port 2222\nPermitRootLogin no\n")
        raise AssertionError("Forventet ValueError når både AllowUsers og AllowGroups mangler")
    except ValueError:
        pass

    # Syntetiske testporter (ikke reelle eksterne porter)
    parsed = parse_hjem_conf(
        'LAN="10.0.0.10:2222"\n'
        'UTE="eks1.example:10022 eks2.example:10443"\n'
        'SERVERNOKKEL="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey"\n'
    )
    assert parsed["lan_host"] == "10.0.0.10"
    assert parsed["lan_ssh_port"] == 2222
    assert parsed["ute"] == ["eks1.example:10022", "eks2.example:10443"]
    assert parsed["server_key"] == "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey"

    self_src = pathlib.Path(__file__).read_text(encoding="utf-8")
    sh_src = (KILDE_MOBIL / "trm-tunnel-nokkel.sh").read_text(encoding="utf-8")
    prod_py = self_src.split("def run_dry_check", 1)[0] + self_src.split("def oppe", 1)[1]
    assert "/var/lock/trm/trm-filetool.lock" in prod_py
    assert 'LOCK_DIR="/var/lock/trm"' in sh_src
    assert not re.search(r"chown\s+root:root\s+/var/lock(?!/trm)", prod_py)
    assert not re.search(r"chown\s+root:root\s+/var/lock(?!/trm)", sh_src)
    assert "SSHD_BIN=" in prod_py and "grep -Ev '^(allowusers|allowgroups) '" in prod_py
    assert '-h "$KEYS_DIR"' in sh_src
    pm_src = (KILDE_MOBIL / "Plugin.pm").read_text(encoding="utf-8")
    assert "qr/^\\/?plugins\\/TrmMobilServer\\/register$/" in pm_src
    basic_src = (KILDE_MOBIL / "HTML/EN/plugins/TrmMobilServer/settings/basic.html").read_text(encoding="utf-8")
    assert "if (fn[ar][ac]) continue;" not in basic_src
    assert "(ai === 0 && aj === pos.length - 1)" in basic_src

    print(f"OK TrmMobilServer-filer: {len(m1)} oppføringer i tar ({len(tar_f1)} bytes)", flush=True)
    print(f"OK Fase 2-filer: {len(m2)} oppføringer i tar ({len(tar_f2)} bytes): {m2}", flush=True)
    print("OK sshd_config-oppdaterer (#‑sikker AllowUsers/AllowGroups, herding, tur-retur tilbake)", flush=True)
    print("DRY-RUN OK (ingen nettkall mot Pi utført)", flush=True)


def oppe(maks, require_hjem=False):
    slutt = time.time() + maks
    while time.time() < slutt:
        try:
            c_reg = int(rpc(["can", "trm", "hjem_registrer", "?"]).get("_can", 0))
            c_brd = int(rpc(["can", "trm", "board", "?"]).get("_can", 0))
            c_hjm = int(rpc(["can", "trm", "hjem", "?"]).get("_can", 0)) if require_hjem else 1
            if c_reg == 1 and c_brd == 1 and c_hjm == 1:
                try:
                    urllib.request.urlopen(f"http://{PI}:9000/plugins/TrmMobilServer/register", timeout=4)
                except urllib.error.HTTPError as he:
                    if he.code == 405:
                        return True
        except Exception:
            pass
        time.sleep(3)
    return False


def tilbake(backup_dir=None):
    # Finn aktiv tunnel-sshd_config først så vi kan rense den også ved backup_dir=None
    probe = ssh(
        f"CONF=''; "
        f"for p in /proc/[0-9]*/cmdline; do "
        f"  c=$(tr '\\0' ' ' < \"$p\" 2>/dev/null || true); "
        f"  case \"$c\" in *sshd*-f*tunnel*) CONF=$(printf '%s' \"$c\" | sed -n 's/.*-f \\([^ ]*\\).*/\\1/p'); break ;; esac; "
        f"done; "
        f"[ -n \"$CONF\" ] || CONF=$(ls {DEFAULT_TUNNEL_SSHD_CONF} 2>/dev/null || true); "
        f"echo \"TUNNEL_CONF=$CONF\"; "
        f"if [ -n \"$CONF\" ] && [ -f \"$CONF\" ]; then sudo cat \"$CONF\"; fi"
    )
    probe_out = probe.stdout.decode(errors="replace")
    tunnel_conf = ""
    orig_conf = ""
    if "\n" in probe_out:
        first_line, orig_conf = probe_out.split("\n", 1)
        if first_line.startswith("TUNNEL_CONF="):
            tunnel_conf = first_line.split("=", 1)[1].strip()

    restore_sshd_cmd = ""
    if backup_dir:
        restore_sshd_cmd = (
            f"if [ -f {backup_dir}/tunnel_sshd_config.bak ] && [ -n \"$TUNNEL_CONF\" ]; then "
            f"sudo cp -p {backup_dir}/tunnel_sshd_config.bak \"$TUNNEL_CONF\"; fi; "
        )
    elif tunnel_conf and orig_conf.strip():
        stripped_conf = strip_trm_from_sshd_config_text(orig_conf)
        if stripped_conf and stripped_conf != orig_conf:
            res_strip = ssh(
                f"CONF={shlex.quote(tunnel_conf)}; "
                f"SSHD_BIN=$([ -x /usr/local/sbin/sshd ] && echo /usr/local/sbin/sshd || PATH=/usr/local/sbin:/usr/sbin:/sbin:$PATH command -v sshd); "
                f"if [ -z \"$SSHD_BIN\" ] || [ ! -x \"$SSHD_BIN\" ]; then echo 'FEIL: Fant ikke sshd-binær (/usr/local/sbin/sshd)'; exit 1; fi; "
                f"TMPD=$(mktemp -d /tmp/trm.XXXXXX); chmod 700 \"$TMPD\"; trap 'rm -rf \"$TMPD\"' EXIT; "
                f"cat > \"$TMPD/strip\" && "
                f"sudo cp -p \"$CONF\" \"$TMPD/prev\" && "
                f"sudo cp \"$TMPD/strip\" \"$CONF\" && "
                f"sudo chmod 0644 \"$CONF\" && sudo chown root:root \"$CONF\" && "
                f"if ! sudo \"$SSHD_BIN\" -t -f \"$CONF\"; then sudo cp -p \"$TMPD/prev\" \"$CONF\"; exit 1; fi; "
                f"echo STRIPPED_SSHD",
                stdin=stripped_conf.encode("utf-8"),
            )
            print((res_strip.stdout + res_strip.stderr).decode(errors="replace").strip(), flush=True)

    restore_board_cmd = ""
    if backup_dir:
        restore_board_cmd = (
            f"if [ -d {backup_dir}/{BOARD_NAVN}/HTML ]; then "
            f"sudo cp -rf {backup_dir}/{BOARD_NAVN}/* {D}/{BOARD_NAVN}/ && sudo chown -R tc:staff {D}/{BOARD_NAVN}; fi; "
        )

    r = ssh(
        f"{SETT}; {STOPP}; "
        f"TUNNEL_CONF={shlex.quote(tunnel_conf)}; "
        f"if [ -z \"$TUNNEL_CONF\" ]; then "
        f"  for p in /proc/[0-9]*/cmdline; do "
        f"    c=$(tr '\\0' ' ' < \"$p\" 2>/dev/null || true); "
        f"    case \"$c\" in *sshd*-f*tunnel*) TUNNEL_CONF=$(printf '%s' \"$c\" | sed -n 's/.*-f \\([^ ]*\\).*/\\1/p'); break ;; esac; "
        f"  done; "
        f"  [ -n \"$TUNNEL_CONF\" ] || TUNNEL_CONF=$(ls {DEFAULT_TUNNEL_SSHD_CONF} 2>/dev/null || true); "
        f"fi; "
        f"{restore_sshd_cmd}"
        f"if [ -n \"$TUNNEL_CONF\" ]; then "
        f"  TUNNEL_PID=''; "
        f"  for p in /proc/[0-9]*/cmdline; do "
        f"    pid=${{p#/proc/}}; pid=${{pid%/cmdline}}; "
        f"    cmd=$(tr '\\0' ' ' < \"$p\" 2>/dev/null || true); "
        f"    case \"$cmd\" in *sshd*\"$TUNNEL_CONF\"*) "
        f"      ppid=$(awk '/^PPid:/ {{ print $2; exit }}' \"/proc/$pid/status\" 2>/dev/null || echo ''); "
        f"      if [ \"$ppid\" = '1' ]; then TUNNEL_PID=\"$pid\"; break; fi ;; "
        f"    esac; "
        f"  done; "
        f"  if [ -n \"$TUNNEL_PID\" ]; then sudo kill -HUP \"$TUNNEL_PID\" || true; echo \"HUP_TILBAKE=$TUNNEL_PID\"; fi; "
        f"fi; "
        f"{restore_board_cmd}"
        f"sett {NAVN} disabled; sudo rm -rf {D}/{NAVN}; "
        f"sudo rm -f /etc/sudoers.d/trm-tunnel {ROTSKRIPT_DEST}; "
        f"if [ -f /opt/.filetool.lst ]; then "
        f"  sudo grep -vxF 'usr/local/sbin/trm-tunnel-nokkel.sh' /opt/.filetool.lst | sudo grep -vxF 'etc/sudoers.d/trm-tunnel' > /tmp/trm-filetool.clean && "
        f"  sudo cp /tmp/trm-filetool.clean /opt/.filetool.lst && sudo chmod 0644 /opt/.filetool.lst && rm -f /tmp/trm-filetool.clean; "
        f"fi; "
        f"sudo mkdir -p /var/lock/trm && sudo chown root:root /var/lock/trm && sudo chmod 0755 /var/lock/trm; "
        f"sudo flock -x /var/lock/trm/trm-filetool.lock filetool.sh -bs; "
        f"sync; {START}; echo FERDIG-TILBAKE"
    )
    print((r.stdout + r.stderr).decode(errors="replace").strip(), flush=True)
    slutt = time.time() + 80
    while time.time() < slutt:
        try:
            if int(rpc(["can", "trm", "board", "?"]).get("_can", 0)) == 1:
                print("TILBAKE-OPPE", flush=True)
                return True
        except Exception:
            pass
        time.sleep(3)
    print("TILBAKE SVARTE IKKE", flush=True)
    return False


def inspect_and_update_sshd(backup_dir):
    # Finn aktiv tunnel sshd_config (aldri port 22 sshd)
    probe = ssh(
        f"CONF=''; "
        f"for p in /proc/[0-9]*/cmdline; do "
        f"  c=$(tr '\\0' ' ' < \"$p\" 2>/dev/null || true); "
        f"  case \"$c\" in *sshd*-f*tunnel*) CONF=$(printf '%s' \"$c\" | sed -n 's/.*-f \\([^ ]*\\).*/\\1/p'); break ;; esac; "
        f"done; "
        f"[ -n \"$CONF\" ] || CONF={DEFAULT_TUNNEL_SSHD_CONF}; "
        f"echo \"TUNNEL_CONF=$CONF\"; "
        f"if [ -f \"$CONF\" ]; then sudo cat \"$CONF\"; else echo '__MISSING_SSHD_CONF__'; fi"
    )
    out = probe.stdout.decode(errors="replace")
    if "__MISSING_SSHD_CONF__" in out:
        raise RuntimeError(f"Fant ikke tunnel sshd_config på Pi:\n{out}")

    first_nl = out.index("\n")
    first_line = out[:first_nl].strip()
    tunnel_conf = first_line.split("=", 1)[1].strip()
    orig_conf = out[first_nl + 1:]

    new_conf, info = update_sshd_config_text(orig_conf)
    print(f"Tunnel sshd_config: {tunnel_conf}", flush=True)
    print(f"Før-inspeksjon: {info}", flush=True)

    # Sikkerhetskopi og atomisk oppdatering + sshd -t + sshd -T (touchtunnel) + reload KUN av tunnel-sshd
    apply_script = (
        f"set -e\n"
        f"CONF={shlex.quote(tunnel_conf)}\n"
        f"SSHD_BIN=$([ -x /usr/local/sbin/sshd ] && echo /usr/local/sbin/sshd || PATH=/usr/local/sbin:/usr/sbin:/sbin:$PATH command -v sshd)\n"
        f"if [ -z \"$SSHD_BIN\" ] || [ ! -x \"$SSHD_BIN\" ]; then\n"
        f"  echo 'FEIL: Fant ikke sshd-binær (/usr/local/sbin/sshd)'\n"
        f"  exit 1\n"
        f"fi\n"
        f"TMPD=$(mktemp -d /tmp/trm.XXXXXX)\n"
        f"chmod 700 \"$TMPD\"\n"
        f"trap 'rm -rf \"$TMPD\"' EXIT\n"
        f"sudo cp -p \"$CONF\" '{backup_dir}/tunnel_sshd_config.bak'\n"
        f"sudo \"$SSHD_BIN\" -T -f \"$CONF\" -C user=touchtunnel,host=localhost,addr=127.0.0.1 > \"$TMPD/touchtunnel.raw\"\n"
        f"grep -Ev '^(allowusers|allowgroups) ' \"$TMPD/touchtunnel.raw\" > \"$TMPD/touchtunnel.before\"\n"
        f"cat > \"$TMPD/sshd.conf.new\"\n"
        f"sudo cp \"$TMPD/sshd.conf.new\" \"$CONF\"\n"
        f"sudo chmod 0644 \"$CONF\" && sudo chown root:root \"$CONF\"\n"
        f"if ! sudo \"$SSHD_BIN\" -t -f \"$CONF\"; then\n"
        f"  echo 'FEIL: sshd -t feilet, ruller tilbake'\n"
        f"  sudo cp -p '{backup_dir}/tunnel_sshd_config.bak' \"$CONF\"\n"
        f"  exit 1\n"
        f"fi\n"
        f"if ! sudo \"$SSHD_BIN\" -T -f \"$CONF\" -C user=touchtunnel,host=localhost,addr=127.0.0.1 > \"$TMPD/touchtunnel.raw\"; then\n"
        f"  echo 'FEIL: sshd -T feilet etter oppdatering, ruller tilbake'\n"
        f"  sudo cp -p '{backup_dir}/tunnel_sshd_config.bak' \"$CONF\"\n"
        f"  exit 1\n"
        f"fi\n"
        f"if ! grep -qi '^passwordauthentication no$' \"$TMPD/touchtunnel.raw\"; then\n"
        f"  echo 'FEIL: Global tunnel-sshd_config har ikke PasswordAuthentication no – avbryter og ruller tilbake.'\n"
        f"  sudo cp -p '{backup_dir}/tunnel_sshd_config.bak' \"$CONF\"\n"
        f"  exit 1\n"
        f"fi\n"
        f"if ! grep -qi '^permitrootlogin no$' \"$TMPD/touchtunnel.raw\"; then\n"
        f"  echo 'FEIL: Global tunnel-sshd_config har ikke PermitRootLogin no – avbryter og ruller tilbake.'\n"
        f"  sudo cp -p '{backup_dir}/tunnel_sshd_config.bak' \"$CONF\"\n"
        f"  exit 1\n"
        f"fi\n"
        f"grep -Ev '^(allowusers|allowgroups) ' \"$TMPD/touchtunnel.raw\" > \"$TMPD/touchtunnel.after\"\n"
        f"if ! cmp -s \"$TMPD/touchtunnel.before\" \"$TMPD/touchtunnel.after\"; then\n"
        f"  echo 'FEIL: touchtunnel sin effektive sshd-konfigurasjon ble endret! Ruller tilbake.'\n"
        f"  sudo cp -p '{backup_dir}/tunnel_sshd_config.bak' \"$CONF\"\n"
        f"  exit 1\n"
        f"fi\n"
        f"TUNNEL_PID=''\n"
        f"for p in /proc/[0-9]*/cmdline; do\n"
        f"  pid=${{p#/proc/}}; pid=${{pid%/cmdline}}\n"
        f"  cmd=$(tr '\\0' ' ' < \"$p\" 2>/dev/null || true)\n"
        f"  case \"$cmd\" in *sshd*\"$CONF\"*)\n"
        f"    ppid=$(awk '/^PPid:/ {{ print $2; exit }}' \"/proc/$pid/status\" 2>/dev/null || echo '')\n"
        f"    if [ \"$ppid\" = '1' ]; then TUNNEL_PID=\"$pid\"; break; fi\n"
        f"  ;; esac\n"
        f"done\n"
        f"if [ -n \"$TUNNEL_PID\" ]; then\n"
        f"  if ! sudo kill -HUP \"$TUNNEL_PID\"; then\n"
        f"    echo 'FEIL: tunnel-sshd reload feilet, ruller tilbake'\n"
        f"    sudo cp -p '{backup_dir}/tunnel_sshd_config.bak' \"$CONF\"\n"
        f"    exit 1\n"
        f"  fi\n"
        f"  echo \"RELOAD_TUNNEL_PID=$TUNNEL_PID\"\n"
        f"else\n"
        f"  echo 'ADVARSEL: Fant ingen kjørende tunnel-sshd master-PID (port 22 urørt)'\n"
        f"fi\n"
    )
    res = ssh(apply_script, stdin=new_conf.encode("utf-8"))
    res_out = (res.stdout + res.stderr).decode(errors="replace").strip()
    print(res_out, flush=True)
    if res.returncode != 0:
        raise RuntimeError(f"Oppdatering av {tunnel_conf} feilet:\n{res_out}")


def seed_qr_prefs_from_conf():
    if not HJEM_CONF.is_file():
        return
    cfg = parse_hjem_conf(HJEM_CONF.read_text(encoding="utf-8"))
    seeded = []
    try:
        if cfg["ute"] and not rpc(["pref", "plugin.trmmobilserver:ute", "?"]).get("_p2"):
            rpc(["pref", "plugin.trmmobilserver:ute", cfg["ute"]])
            seeded.append("ute")
        if cfg["lan_host"] and not rpc(["pref", "plugin.trmmobilserver:lan_host", "?"]).get("_p2"):
            rpc(["pref", "plugin.trmmobilserver:lan_host", cfg["lan_host"]])
            seeded.append("lan_host")
        if cfg["lan_ssh_port"] and not rpc(["pref", "plugin.trmmobilserver:lan_ssh_port", "?"]).get("_p2"):
            rpc(["pref", "plugin.trmmobilserver:lan_ssh_port", cfg["lan_ssh_port"]])
            seeded.append("lan_ssh_port")
        cur_sk = (rpc(["pref", "plugin.trmmobilserver:server_key", "?"]).get("_p2") or "").strip()
        if cfg["server_key"].startswith("ssh-ed25519 ") and not cur_sk:
            rpc(["pref", "plugin.trmmobilserver:server_key", cfg["server_key"]])
            seeded.append("server_key")
    except Exception:
        return
    if seeded:
        print(f"OK forhåndsutfylte fra lokal hjem.conf: {', '.join(seeded)}", flush=True)


def main():
    args = sys.argv[1:]
    if any(a in ("--sjekk", "--torr", "--dry-run") for a in args):
        run_dry_check()
        return

    spiller = [p["name"] for p in rpc(["serverstatus", 0, 50]).get("players_loop", []) if p.get("isplaying")]
    if spiller:
        print("AVBRUTT: spiller nå:", spiller, flush=True)
        sys.exit(3)

    if args and args[0] == "tilbake":
        print("Fremdrift: 1/2", flush=True)
        ok = tilbake()
        print("Fremdrift: 2/2", flush=True)
        sys.exit(0 if ok else 4)

    print("Fremdrift: 1/6", flush=True)
    try:
        validate_local_files()
        tar_f1, tar_f2 = build_packages()
    except Exception as exc:
        print(f"FEIL: lokal validering/pakking feilet: {exc}", flush=True)
        sys.exit(2)

    had_hjem = False
    try:
        had_hjem = int(rpc(["can", "trm", "hjem", "?"]).get("_can", 0)) == 1
    except Exception:
        pass

    # Lyrion fjerner plugins som ikke står i plugin.extensions:plugin ved omstart
    inn = dict(rpc(["pref", "plugin.extensions:plugin", "?"]).get("_p2") or {})
    if inn.get(NAVN) != "1":
        ny = dict(inn)
        ny[NAVN] = "1"
        rpc(["pref", "plugin.extensions:plugin", ny])
        time.sleep(2)
    print("Fremdrift: 2/6", flush=True)

    # Stopp Lyrion, ta sikkerhetskopier, legg inn TrmMobilServer + rotskript + gruppe/mappe (TrmHjemmeforbindelse urørt)
    r1 = ssh(
        f"{SETT}; {STOPP}; "
        f"K=/mnt/mmcblk0p2/plugin-kopi-mobil-$(date +%Y%m%d-%H%M%S); "
        f"sudo mkdir -p $K; sudo cp {SP} $K/; "
        f"[ -d {D}/{NAVN} ] && sudo cp -r {D}/{NAVN} $K/; "
        f"[ -f {ROTSKRIPT_DEST} ] && sudo cp -p {ROTSKRIPT_DEST} $K/; "
        f"sudo mkdir -p $K/{BOARD_NAVN}/HTML/EN/plugins/{BOARD_NAVN}/html $K/{BOARD_NAVN}/HTML/EN/plugins/{BOARD_NAVN}/settings; "
        f"[ -f {D}/{BOARD_NAVN}/Plugin.pm ] && sudo cp -p {D}/{BOARD_NAVN}/Plugin.pm $K/{BOARD_NAVN}/; "
        f"[ -f {D}/{BOARD_NAVN}/Settings.pm ] && sudo cp -p {D}/{BOARD_NAVN}/Settings.pm $K/{BOARD_NAVN}/; "
        f"[ -f {D}/{BOARD_NAVN}/install.xml ] && sudo cp -p {D}/{BOARD_NAVN}/install.xml $K/{BOARD_NAVN}/; "
        f"[ -f {D}/{BOARD_NAVN}/strings.txt ] && sudo cp -p {D}/{BOARD_NAVN}/strings.txt $K/{BOARD_NAVN}/; "
        f"[ -f {D}/{BOARD_NAVN}/HTML/EN/plugins/{BOARD_NAVN}/html/layout.html ] && sudo cp -p {D}/{BOARD_NAVN}/HTML/EN/plugins/{BOARD_NAVN}/html/layout.html $K/{BOARD_NAVN}/HTML/EN/plugins/{BOARD_NAVN}/html/; "
        f"[ -f {D}/{BOARD_NAVN}/HTML/EN/plugins/{BOARD_NAVN}/html/fjern.html ] && sudo cp -p {D}/{BOARD_NAVN}/HTML/EN/plugins/{BOARD_NAVN}/html/fjern.html $K/{BOARD_NAVN}/HTML/EN/plugins/{BOARD_NAVN}/html/; "
        f"[ -f {D}/{BOARD_NAVN}/HTML/EN/plugins/{BOARD_NAVN}/settings/basic.html ] && sudo cp -p {D}/{BOARD_NAVN}/HTML/EN/plugins/{BOARD_NAVN}/settings/basic.html $K/{BOARD_NAVN}/HTML/EN/plugins/{BOARD_NAVN}/settings/; "
        f"TMPD=$(mktemp -d /tmp/trm.XXXXXX); chmod 700 \"$TMPD\"; trap 'rm -rf \"$TMPD\"' EXIT; "
        f"tar -xf - -C \"$TMPD\" && chmod -R u+rwX \"$TMPD\" && "
        f"sudo rm -rf {D}/{NAVN} && sudo cp -r \"$TMPD/{NAVN}\" {D}/ && sudo chown -R tc:staff {D}/{NAVN} && "
        f"sudo install -m 0755 -o root -g root \"$TMPD/{NAVN}/trm-tunnel-nokkel.sh\" {ROTSKRIPT_DEST} && "
        f"(grep -q '^trmtunnel:' /etc/group || sudo addgroup trmtunnel) && "
        f"sudo mkdir -p {TRM_KEYS_DIR} && sudo chown root:root {TRM_KEYS_DIR} && sudo chmod 0755 {TRM_KEYS_DIR} && "
        f"sett {NAVN} enabled && sync && echo KOPI=$K && echo FERDIG-MOBIL",
        stdin=tar_f1,
    )
    ut1 = (r1.stdout + r1.stderr).decode(errors="replace")
    print(ut1.strip(), flush=True)
    if "FERDIG-MOBIL" not in ut1:
        print("FEIL under TrmMobilServer-installasjon", flush=True)
        ssh(START)
        sys.exit(2)

    m_kopi = re.search(r"KOPI=(\S+)", ut1)
    backup_dir = m_kopi.group(1) if m_kopi else None
    print("Fremdrift: 3/6", flush=True)

    # Inspiser og oppdater tunnel sshd_config + sudoers + /opt/.filetool.lst + filetool.sh -b
    try:
        inspect_and_update_sshd(backup_dir)
    except Exception as exc:
        print(f"FEIL under sshd_config-oppdatering: {exc}", flush=True)
        tilbake(backup_dir)
        sys.exit(2)

    entries_cmd = " ".join(f'"{e}"' for e in FILETOOL_FIXED_ENTRIES)
    sys_prep = ssh(
        f"set -e\n"
        f"if ! sudo -n -l {ROTSKRIPT_DEST} >/dev/null 2>&1; then\n"
        f"  if [ -d /etc/sudoers.d ] && ! grep -q 'trm-tunnel-nokkel.sh' /etc/sudoers /etc/sudoers.d/* 2>/dev/null; then\n"
        f"    echo 'tc ALL=(root) NOPASSWD: {ROTSKRIPT_DEST}' | sudo tee /etc/sudoers.d/trm-tunnel >/dev/null\n"
        f"    sudo chmod 0440 /etc/sudoers.d/trm-tunnel\n"
        f"    if ! sudo visudo -cf /etc/sudoers.d/trm-tunnel; then sudo rm -f /etc/sudoers.d/trm-tunnel; exit 1; fi\n"
        f"  fi\n"
        f"fi\n"
        f"for e in {entries_cmd}; do\n"
        f"  grep -qxF \"$e\" /opt/.filetool.lst || echo \"$e\" | sudo tee -a /opt/.filetool.lst >/dev/null\n"
        f"done\n"
        f"if [ -f /etc/sudoers.d/trm-tunnel ]; then\n"
        f"  grep -qxF 'etc/sudoers.d/trm-tunnel' /opt/.filetool.lst || echo 'etc/sudoers.d/trm-tunnel' | sudo tee -a /opt/.filetool.lst >/dev/null\n"
        f"fi\n"
        f"sudo mkdir -p /var/lock/trm && sudo chown root:root /var/lock/trm && sudo chmod 0755 /var/lock/trm\n"
        f"sudo flock -x /var/lock/trm/trm-filetool.lock filetool.sh -bs\n"
        f"echo FERDIG-FILETOOL\n"
    )
    ut_ft = (sys_prep.stdout + sys_prep.stderr).decode(errors="replace")
    print(ut_ft.strip(), flush=True)
    if "FERDIG-FILETOOL" not in ut_ft:
        print("FEIL under filetool/sudoers-oppsett – ruller tilbake", flush=True)
        tilbake(backup_dir)
        sys.exit(2)
    print("Fremdrift: 4/6", flush=True)

    # Fase 2: rull ut oppdatert TrmTouchBoard fjern.html + settings/basic.html og start Lyrion
    r2 = ssh(
        f"TMPD=$(mktemp -d /tmp/trm-b2.XXXXXX); chmod 700 \"$TMPD\"; trap 'rm -rf \"$TMPD\"' EXIT; "
        f"tar -xf - -C \"$TMPD\" && "
        f"sudo cp -r \"$TMPD/{BOARD_NAVN}\"/* {D}/{BOARD_NAVN}/ && "
        f"sudo chown -R tc:staff {D}/{BOARD_NAVN} && sync && echo FERDIG-FASE2; {START}",
        stdin=tar_f2,
    )
    ut2 = (r2.stdout + r2.stderr).decode(errors="replace")
    print(ut2.strip(), flush=True)
    if "FERDIG-FASE2" not in ut2:
        print("FEIL under Fase 2-utrulling – ruller tilbake", flush=True)
        tilbake(backup_dir)
        sys.exit(2)
    print("Fremdrift: 5/6", flush=True)

    if not oppe(90, require_hjem=had_hjem):
        print("FEIL: Kommandoer (hjem_registrer / board / hjem) svarer ikke – ruller tilbake", flush=True)
        tilbake(backup_dir)
        sys.exit(4)

    seed_qr_prefs_from_conf()
    print("Fremdrift: 6/6", flush=True)
    print("MOBIL-OPPE", flush=True)


if __name__ == "__main__":
    main()
