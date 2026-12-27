#!/bin/sh
# TRM Hjemmeforbindelse: holder SSH-tunnel til Lyrion-serveren.
# Hjemme: tunnel til LAN-adressen (ingen omvei via internett). Borte: til UTE-adressene.
# SqueezePlay peker alltid på 127.0.0.1; svar.sh svarer på serversøket når tunnelen er oppe.
# Status i /tmp/hjem.status: Hjemme | Via internett | Hjemme (direkte) | Ingen kontakt | Av
H=/etc/squeezeplay/userpath/hjem
ST=/tmp/hjem.status
LOG=/tmp/hjem.log
echo $$ > /tmp/hjem.pid

logg() { [ -f $LOG ] && [ $(wc -c < $LOG) -gt 40000 ] && tail -n 80 $LOG > $LOG.1 && mv $LOG.1 $LOG; echo "$(date '+%F %T') $*" >> $LOG; }
status() { [ "$(cat $ST 2>/dev/null)" = "$1" ] || { echo "$1" > $ST.ny; mv $ST.ny $ST; logg "status: $1"; }; }

# Svar på SqueezePlays serversøk (UDP 3483): adresse i IPAD, ellers ekte data fra serveren
lag_svar() {  # $1 = ip, eller tom = ikke svar
  if [ -z "$1" ]; then rm -f /tmp/hjem.svar; return; fi
  printf "ENAME\\$(printf %03o ${#NAVN})${NAVN}IPAD\\$(printf %03o ${#1})${1}JSON\\$(printf %03o ${#JSONPORT})${JSONPORT}VERS\\$(printf %03o ${#VERS})${VERS}UUID\\$(printf %03o ${#UUID})${UUID}" > /tmp/hjem.svar.ny
  mv /tmp/hjem.svar.ny /tmp/hjem.svar
}

# Vertsnøkkel låst: bare serverens egen nøkkel godtas, for alle adresser i oppsettet
lag_known_hosts() {
  mkdir -p $H/.ssh; chmod 700 $H/.ssh
  : > $H/.ssh/known_hosts.ny
  for A in $LAN $UTE; do
    h=${A%:*}; p=${A##*:}
    echo "$h $SERVERNOKKEL" >> $H/.ssh/known_hosts.ny
    echo "[$h]:$p $SERVERNOKKEL" >> $H/.ssh/known_hosts.ny
  done
  mv $H/.ssh/known_hosts.ny $H/.ssh/known_hosts
}

nett() { ip -4 addr 2>/dev/null | grep "inet " | grep -v 127.0.0.1; ip route 2>/dev/null | grep default; }

svarer() {  # SSH-banner innen 2 s?
  nc -w 2 ${1%:*} ${1##*:} </dev/null 2>/dev/null | head -c 4 | grep -q SSH
}

DB=
stopp_db() { [ -n "$DB" ] && kill $DB 2>/dev/null; DB=; }
trap 'stopp_db; rm -f /tmp/hjem.svar; exit 0' TERM INT

# Reload system inetd only (never the tunnel UDP discovery inetd in /tmp/hjem-inetd.pid)
hup_system_inetd() {
  hp=$(cat /tmp/hjem-inetd.pid 2>/dev/null)
  for p in $(pidof inetd 2>/dev/null); do
    [ "$p" != "$hp" ] && kill -HUP "$p" 2>/dev/null
  done
}

# Steng innkommende SSH (port 22 / dropbear-daemon eller inetd, ALDRI utgående dbclient $DB) og evt. CF 9.0.x Telnet (port 23) utenfor hjemmenett
lukk_ssh_ute() {
  if [ -f /var/run/dropbear.pid ]; then
    dp=$(cat /var/run/dropbear.pid 2>/dev/null)
    if [ -n "$dp" ] && [ "$dp" != "$DB" ] && kill -0 "$dp" 2>/dev/null; then
      : > $H/ssh_var_paa
      /etc/init.d/dropbear stop >/dev/null 2>&1 || kill "$dp" 2>/dev/null
      rm -f /var/run/dropbear.pid
      logg "stengte innkommende SSH (port 22) utenfor hjemmenett"
    fi
  fi
  if [ -f /etc/inetd.conf ] && grep -q '^ssh[[:space:]]' /etc/inetd.conf 2>/dev/null; then
    : > $H/inetd_ssh_var_paa
    if sed 's/^ssh\([[:space:]]\)/#ssh\1/' /etc/inetd.conf > /etc/inetd.conf.trm 2>/dev/null; then
      mv /etc/inetd.conf.trm /etc/inetd.conf
      hup_system_inetd
      logg "closed incoming SSH (inetd port 22) outside home LAN"
    else
      rm -f /etc/inetd.conf.trm
    fi
  fi
  if [ -f /etc/inetd.conf ] && grep -q '^telnet[[:space:]]' /etc/inetd.conf 2>/dev/null; then
    if sed 's/^telnet\([[:space:]]\)/#telnet\1/' /etc/inetd.conf > /etc/inetd.conf.trm 2>/dev/null; then
      mv /etc/inetd.conf.trm /etc/inetd.conf
      hup_system_inetd
      logg "closed incoming Telnet (inetd port 23) outside home LAN"
    else
      rm -f /etc/inetd.conf.trm
    fi
  fi
  if pidof telnetd >/dev/null 2>&1 || netstat -ltn 2>/dev/null | grep -q ":23 "; then
    [ -x /etc/init.d/telnetd ] && /etc/init.d/telnetd stop >/dev/null 2>&1
    killall telnetd >/dev/null 2>&1
    logg "stengte innkommende Telnet (port 23) utenfor hjemmenett"
  fi
}

# Åpne innkommende SSH igjen kun etter verifisert Ed25519-hjemmetilkobling (eller fysisk Av på skjerm)
aapne_ssh_hjemme() {
  if [ -f $H/ssh_var_paa ]; then
    dp=$(cat /var/run/dropbear.pid 2>/dev/null)
    if [ -z "$dp" ] || ! kill -0 "$dp" 2>/dev/null; then
      [ -x /etc/init.d/dropbear ] && /etc/init.d/dropbear start >/dev/null 2>&1
      logg "åpnet innkommende SSH (port 22) igjen"
    fi
  fi
  if [ -f $H/inetd_ssh_var_paa ] && [ -f /etc/inetd.conf ] && grep -q '^#ssh[[:space:]]' /etc/inetd.conf 2>/dev/null; then
    if sed 's/^#ssh\([[:space:]]\)/ssh\1/' /etc/inetd.conf > /etc/inetd.conf.trm 2>/dev/null; then
      mv /etc/inetd.conf.trm /etc/inetd.conf
      hup_system_inetd
      logg "re-opened incoming SSH (inetd port 22)"
    else
      rm -f /etc/inetd.conf.trm
    fi
  fi
}

kjor() {  # $1 = adresse:port, $2 = status ved oppkobling
  h=${1%:*}; p=${1##*:}
  logg "kobler til $1"
  jp="${JSONPORT:-9000}"
  HOME="$H" dbclient -N -K 10 -o ExitOnForwardFailure=yes -o BatchMode=yes -i "$H/id_hjem" -p "$p" \
    -L 3483:127.0.0.1:3483 -L "${jp}:127.0.0.1:${jp}" "$BRUKER@$h" >> "$LOG" 2>&1 &
  DB=$!
  i=0
  while [ $i -lt 15 ]; do
    kill -0 $DB 2>/dev/null || { logg "dbclient avsluttet"; DB=; return 1; }
    netstat -ltn 2>/dev/null | grep -q "127.0.0.1:${jp} " && break
    sleep 1; i=$((i+1))
  done
  [ $i -ge 15 ] && { logg "ingen videresending etter 15 s"; stopp_db; return 1; }
  lag_svar 127.0.0.1
  status "$2"
  if [ "$2" = Hjemme ]; then aapne_ssh_hjemme; else lukk_ssh_ute; fi
  N0=$(nett); t=0
  while kill -0 $DB 2>/dev/null; do
    sleep 1; t=$((t+1))
    [ "$2" != Hjemme ] && { [ -f /var/run/dropbear.pid ] || pidof telnetd >/dev/null 2>&1 || { [ $((t % 10)) -eq 0 ] && grep -q '^ssh[[:space:]]\|^telnet[[:space:]]' /etc/inetd.conf 2>/dev/null; }; } && lukk_ssh_ute
    [ "$(cat $H/aktiv 2>/dev/null)" = 0 ] && { logg "slått av"; stopp_db; return 0; }
    if [ "$(nett)" != "$N0" ]; then logg "nettet endret seg"; [ "$2" = Hjemme ] && lukk_ssh_ute; stopp_db; return 0; fi
    # Via internett, men hjemme likevel (f.eks. LAN-tjenesten var nede): bytt hvert 60. s
    if [ "$2" = "Via internett" ] && [ $((t % 60)) -eq 0 ] && svarer $LAN; then logg "LAN svarer, bytter"; stopp_db; return 0; fi
  done
  logg "tunnel brutt"; DB=; return 0
}

[ "$(cat $H/aktiv 2>/dev/null)" = 0 ] || lukk_ssh_ute

while :; do
  VERS=9.1.1; . $H/hjem.conf
  [ -f $H/aktiv ] || echo 1 > $H/aktiv
  if [ "$(cat $H/aktiv)" = 0 ]; then aapne_ssh_hjemme; status Av; lag_svar ""; sleep 5; continue; fi
  lag_known_hosts
  # Kommer ikke tunnelen opp (f.eks. sperret nøkkel), prøves neste mulighet
  if svarer $LAN && kjor $LAN Hjemme; then :
  else
    brukt=
    for U in $UTE; do
      if svarer $U && kjor $U "Via internett"; then brukt=1; break; fi
    done
    if [ -z "$brukt" ]; then
      # Reserve hjemme: tunneltjenesten svarer ikke, men Lyrion gjør det
      if nc -w 2 ${LAN%:*} $JSONPORT </dev/null >/dev/null 2>&1; then
        lag_svar ${LAN%:*}; status "Hjemme (direkte)"
      else
        lag_svar ""; lukk_ssh_ute; status "Ingen kontakt"; sleep 7
      fi
    fi
  fi
  sleep 3
done
