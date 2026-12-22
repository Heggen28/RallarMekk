#!/bin/sh
set -eu
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH
umask 077

# Låst rotskript for TRM Mobilserver (mobil/PC SSH-tunnelnøkler).
# Kjøres via sudo av Lyrion-pluginen eller manuelt som root.
# Bruk:
#   trm-tunnel-nokkel.sh [--sync-backup] opprett <sshUser> <9000|3483+9000> <pubkey> <mac>
#   trm-tunnel-nokkel.sh [--sync-backup] sperr <sshUser>
#   trm-tunnel-nokkel.sh [--sync-backup] tillat <sshUser>
#   trm-tunnel-nokkel.sh [--sync-backup] modus <sshUser> <9000|3483+9000>
#   trm-tunnel-nokkel.sh [--sync-backup] slett <sshUser>
#   trm-tunnel-nokkel.sh [--sync-backup] touch-sperr <touchMac>
#   trm-tunnel-nokkel.sh [--sync-backup] touch-tillat <touchMac>

KEYS_DIR="/usr/local/etc/ssh/tunnel/trm_keys"
TOUCH_KEYS_DIR="/usr/local/etc/ssh/tunnel"
TOUCH_KEYS_FILE="${TOUCH_KEYS_DIR}/authorized_keys"
TOUCH_USER="touchtunnel"
TUNNEL_GROUP="trmtunnel"
LOCK_DIR="/var/lock/trm"
LOCK_FILE="${LOCK_DIR}/trm-tunnel-nokkel.lock"
FILETOOL_LOCK="${LOCK_DIR}/trm-filetool.lock"

NL=$(printf '\nX'); NL=${NL%X}
CR=$(printf '\r')

die() {
    echo "FEIL: $*" >&2
    exit 1
}

reject_symlink() {
    [ ! -L "$1" ] || die "Symlink avvist: $1"
}

no_newlines() {
    case "$1" in
        *"$NL"*|*"$CR"*) return 1 ;;
    esac
    return 0
}

validate_user() {
    no_newlines "$1" || die "Ugyldig brukernavn"
    printf '%s\n' "$1" | grep -Eq '^trmmob([1-9][0-9]*)$' || die "Ugyldig brukernavn: ma matche ^trmmob([1-9][0-9]*)$"
}

validate_mode() {
    no_newlines "$1" || die "Ugyldig modus"
    case "$1" in
        9000|3483+9000) return 0 ;;
        *) die "Ugyldig portmodus: kun 9000 eller 3483+9000 tillatt" ;;
    esac
}

validate_pubkey() {
    no_newlines "$1" || die "Ugyldig offentlig nokkel (linjeskift ikke tillatt)"
    printf '%s\n' "$1" | grep -Eq '^ssh-ed25519 [A-Za-z0-9+/=]{20,128}( [A-Za-z0-9._@-]{1,64})?$' \
        || die "Ugyldig offentlig nokkel (ma vaere enkeltlinje ssh-ed25519)"
}

validate_mac() {
    no_newlines "$1" || die "Ugyldig MAC"
    printf '%s\n' "$1" | grep -Eq '^02:[0-9a-f]{2}(:[0-9a-f]{2}){4}$' \
        || die "Ugyldig virtuell MAC (ma matche 02:xx:xx:xx:xx:xx med sma bokstaver)"
}

validate_touch_mac() {
    no_newlines "$1" || die "Ugyldig Touch-MAC"
    printf '%s\n' "$1" | grep -Eq '^[0-9a-f]{2}(:[0-9a-f]{2}){5}$' \
        || die "Ugyldig Touch-MAC (ma matche xx:xx:xx:xx:xx:xx med sma bokstaver)"
}

update_touch_key_state() {
    target_mac="$1"
    want_sperr="$2"
    reject_symlink "$TOUCH_KEYS_DIR"
    reject_symlink "$TOUCH_KEYS_FILE"
    [ -f "$TOUCH_KEYS_FILE" ] || die "Fant ikke Touch-nokkelfil ($TOUCH_KEYS_FILE)"

    tmp_file=$(mktemp "${TOUCH_KEYS_DIR}/.trmtouch.XXXXXX")
    if awk -v mac="$target_mac" -v sperr="$want_sperr" '
        BEGIN { found = 0; pat = "(^|[[:space:]])" mac "[[:space:]]*$" }
        {
            line = $0
            sub(/\r$/, "", line)
            low = tolower(line)
            if (low ~ pat) {
                found = 1
                while (substr(line, 1, 9) == "#SPERRET ") {
                    line = substr(line, 10)
                }
                if (sperr == 1) {
                    line = "#SPERRET " line
                }
            }
            print line
        }
        END {
            if (!found) exit 42
        }
    ' "$TOUCH_KEYS_FILE" > "$tmp_file"; then
        chown root:root "$tmp_file"
        chmod 0644 "$tmp_file"
        mv -f "$tmp_file" "$TOUCH_KEYS_FILE"
    else
        rc=$?
        rm -f "$tmp_file"
        if [ "$rc" -eq 42 ]; then
            die "Touch-en ($target_mac) har ingen nokkel i authorized_keys"
        fi
        die "Kunne ikke oppdatere Touch-nokkelfilen"
    fi
}

trigger_backup() {
    if [ "$SYNC_BACKUP" -eq 1 ]; then
        flock -x "$FILETOOL_LOCK" filetool.sh -bs
    else
        ( exec 9>&-; flock -x "$FILETOOL_LOCK" filetool.sh -bs ) </dev/null >/dev/null 2>&1 &
    fi
}

kill_user_procs() {
    target_user="$1"
    uid=$(awk -F: -v u="$target_user" '$1 == u { print $3; exit }' /etc/passwd 2>/dev/null || true)
    case "$uid" in
        ""|*[!0-9]*|0) return 0 ;;
    esac
    for st in /proc/[0-9]*/status; do
        [ -r "$st" ] || continue
        pid_uid=$(awk '/^Uid:/ { print $2; exit }' "$st" 2>/dev/null || true)
        if [ "$pid_uid" = "$uid" ]; then
            pid=${st#/proc/}
            pid=${pid%/status}
            kill -KILL "$pid" 2>/dev/null || true
        fi
    done
}

build_key_line() {
    mode="$1"
    pubkey="$2"
    mac="$3"
    sperret="$4"

    if [ "$mode" = "9000" ]; then
        opts='restrict,port-forwarding,permitopen="127.0.0.1:9000"'
    else
        opts='restrict,port-forwarding,permitopen="127.0.0.1:3483",permitopen="127.0.0.1:9000"'
    fi

    if [ "$sperret" -eq 1 ]; then
        printf '#SPERRET %s %s %s\n' "$opts" "$pubkey" "$mac"
    else
        printf '%s %s %s\n' "$opts" "$pubkey" "$mac"
    fi
}

write_key_file() {
    key_file="$1"
    line="$2"
    reject_symlink "$key_file"
    tmp_file=$(mktemp "${KEYS_DIR}/.trmkey.XXXXXX")
    printf '%s\n' "$line" > "$tmp_file"
    chown root:root "$tmp_file"
    chmod 0644 "$tmp_file"
    mv -f "$tmp_file" "$key_file"
}

ensure_group_and_dir() {
    if ! grep -q "^${TUNNEL_GROUP}:" /etc/group; then
        addgroup "$TUNNEL_GROUP"
    fi
    reject_symlink "$KEYS_DIR"
    install -d -o root -g root -m 0755 "$KEYS_DIR"
}

ensure_user_and_shadow() {
    target_user="$1"
    shell_bin="/bin/false"
    [ -x /bin/false ] || shell_bin="/sbin/nologin"
    if ! grep -q "^${target_user}:" /etc/passwd; then
        adduser -D -H -h "$KEYS_DIR" -G "$TUNNEL_GROUP" -s "$shell_bin" "$target_user"
    fi
    cur_home=$(awk -F: -v u="$target_user" '$1 == u { print $6; exit }' /etc/passwd 2>/dev/null || true)
    if [ -n "$cur_home" ] && [ "$cur_home" != "$KEYS_DIR" ]; then
        cp -p /etc/passwd "/etc/passwd.tmp.$$"
        awk -F: -v OFS=: -v u="$target_user" -v d="$KEYS_DIR" '$1 == u { $6 = d } { print }' /etc/passwd > "/etc/passwd.tmp.$$"
        mv "/etc/passwd.tmp.$$" /etc/passwd
    fi
    if [ -f /etc/shadow ] && grep -q "^${target_user}:" /etc/shadow; then
        cp -p /etc/shadow "/etc/shadow.tmp.$$"
        awk -F: -v OFS=: -v u="$target_user" '$1 == u { $2 = "*" } { print }' /etc/shadow > "/etc/shadow.tmp.$$"
        mv "/etc/shadow.tmp.$$" /etc/shadow
    fi
}

remove_user_from_etc() {
    target_user="$1"
    if [ -f /etc/passwd ] && grep -q "^${target_user}:" /etc/passwd; then
        cp -p /etc/passwd "/etc/passwd.tmp.$$"
        awk -F: -v u="$target_user" '$1 != u { print }' /etc/passwd > "/etc/passwd.tmp.$$"
        mv "/etc/passwd.tmp.$$" /etc/passwd
    fi
    if [ -f /etc/shadow ] && grep -q "^${target_user}:" /etc/shadow; then
        cp -p /etc/shadow "/etc/shadow.tmp.$$"
        awk -F: -v u="$target_user" '$1 != u { print }' /etc/shadow > "/etc/shadow.tmp.$$"
        mv "/etc/shadow.tmp.$$" /etc/shadow
    fi
    if [ -f /etc/group ]; then
        cp -p /etc/group "/etc/group.tmp.$$"
        awk -F: -v OFS=: -v u="$target_user" '
            $1 == u { next }
            {
                n = split($4, m, ",")
                out = ""
                for (i = 1; i <= n; i++) {
                    if (m[i] != "" && m[i] != u) {
                        out = (out == "" ? m[i] : out "," m[i])
                    }
                }
                $4 = out
                print
            }
        ' /etc/group > "/etc/group.tmp.$$"
        mv "/etc/group.tmp.$$" /etc/group
    fi
}

SYNC_BACKUP=0
if [ "${1:-}" = "--sync-backup" ]; then
    SYNC_BACKUP=1
    shift
fi

CMD="${1:-}"
[ -n "$CMD" ] || die "Mangler underkommando (opprett|sperr|tillat|modus|slett)"
shift

reject_symlink "$LOCK_DIR"
install -d -o root -g root -m 0755 "$LOCK_DIR"
reject_symlink "$LOCK_FILE"
reject_symlink "$FILETOOL_LOCK"
exec 9>"$LOCK_FILE"
flock -x 9

case "$CMD" in
    opprett)
        [ "$#" -eq 4 ] || die "Bruk: opprett <sshUser> <9000|3483+9000> <pubkey> <mac>"
        USER="$1"
        MODE="$2"
        PUBKEY="$3"
        MAC="$4"
        validate_user "$USER"
        validate_mode "$MODE"
        validate_pubkey "$PUBKEY"
        validate_mac "$MAC"

        ensure_group_and_dir
        ensure_user_and_shadow "$USER"
        LINE=$(build_key_line "$MODE" "$PUBKEY" "$MAC" 0)
        write_key_file "${KEYS_DIR}/${USER}" "$LINE"
        trigger_backup
        ;;

    sperr)
        [ "$#" -eq 1 ] || die "Bruk: sperr <sshUser>"
        USER="$1"
        validate_user "$USER"
        KEY_FILE="${KEYS_DIR}/${USER}"
        [ -f "$KEY_FILE" ] || die "Fant ikke nokkelfil for $USER"

        CUR=$(head -n 1 "$KEY_FILE")
        while case "$CUR" in "#SPERRET "*) true ;; *) false ;; esac; do
            CUR=${CUR#"#SPERRET "}
        done
        write_key_file "$KEY_FILE" "#SPERRET ${CUR}"
        kill_user_procs "$USER"
        trigger_backup
        ;;

    tillat)
        [ "$#" -eq 1 ] || die "Bruk: tillat <sshUser>"
        USER="$1"
        validate_user "$USER"
        KEY_FILE="${KEYS_DIR}/${USER}"
        [ -f "$KEY_FILE" ] || die "Fant ikke nokkelfil for $USER"

        CUR=$(head -n 1 "$KEY_FILE")
        while case "$CUR" in "#SPERRET "*) true ;; *) false ;; esac; do
            CUR=${CUR#"#SPERRET "}
        done
        write_key_file "$KEY_FILE" "$CUR"
        trigger_backup
        ;;

    modus)
        [ "$#" -eq 2 ] || die "Bruk: modus <sshUser> <9000|3483+9000>"
        USER="$1"
        MODE="$2"
        validate_user "$USER"
        validate_mode "$MODE"
        KEY_FILE="${KEYS_DIR}/${USER}"
        [ -f "$KEY_FILE" ] || die "Fant ikke nokkelfil for $USER"

        CUR=$(head -n 1 "$KEY_FILE")
        WAS_SPERRET=0
        while case "$CUR" in "#SPERRET "*) true ;; *) false ;; esac; do
            WAS_SPERRET=1
            CUR=${CUR#"#SPERRET "}
        done

        HAD_3483=0
        case "$CUR" in
            *'permitopen="127.0.0.1:3483"'*) HAD_3483=1 ;;
        esac
        PREV_MODE="9000"
        [ "$HAD_3483" -eq 1 ] && PREV_MODE="3483+9000"

        REST=$(printf '%s\n' "$CUR" | sed 's/^[^ ]* //')
        MAC=$(printf '%s\n' "$REST" | awk '{ print $NF }')
        PUBKEY=$(printf '%s\n' "$REST" | awk '{ sub(/[[:space:]]+[^[:space:]]+$/, ""); print }')
        validate_pubkey "$PUBKEY"
        validate_mac "$MAC"

        LINE=$(build_key_line "$MODE" "$PUBKEY" "$MAC" "$WAS_SPERRET")
        write_key_file "$KEY_FILE" "$LINE"

        if [ "$PREV_MODE" != "$MODE" ]; then
            kill_user_procs "$USER"
        fi
        trigger_backup
        ;;

    slett)
        [ "$#" -eq 1 ] || die "Bruk: slett <sshUser>"
        USER="$1"
        validate_user "$USER"

        kill_user_procs "$USER"
        rm -f "${KEYS_DIR}/${USER}"
        remove_user_from_etc "$USER"
        trigger_backup
        ;;

    touch-sperr)
        [ "$#" -eq 1 ] || die "Bruk: touch-sperr <touchMac>"
        MAC="$1"
        validate_touch_mac "$MAC"
        update_touch_key_state "$MAC" 1
        # Alle fysiske Touch-er deler systembrukeren touchtunnel (Spor A).
        # Ikke drep hele UID-en her, sa andre Touch-er pa reise beholder forbindelsen.
        trigger_backup
        ;;

    touch-tillat)
        [ "$#" -eq 1 ] || die "Bruk: touch-tillat <touchMac>"
        MAC="$1"
        validate_touch_mac "$MAC"
        update_touch_key_state "$MAC" 0
        trigger_backup
        ;;

    *)
        die "Ukjent underkommando: $CMD"
        ;;
esac

exit 0
