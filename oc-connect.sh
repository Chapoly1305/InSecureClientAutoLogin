#!/bin/bash
# openconnect variant of vpn-script.sh: same Keychain password + yksofttoken OTP,
# but split-tunnels only campus ranges via vpn-slice, so Tailscale (and IPv6) keep working.
#
#   ./oc-connect.sh connect [-f] [route ...]   # backgrounds by default; -f: stay in foreground
#   ./oc-connect.sh disconnect                 # also stops the 7-hour reconnect job
#   ./oc-connect.sh status
#   ./oc-connect.sh store-password   # copy the VPN password to the wrapper's root-only file
#
# Extra routes (CIDR or *.gmu.edu host) are added to 129.174.0.0/16 10.0.0.0/8.
# Passwordless when sudo/gmu-openconnect is installed (install lines at the top of sudo/*);
# otherwise falls back to plain sudo, which asks for the Mac password.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
USERNAME=$(sed -nE 's/^USERNAME="?([^"#[:space:]]*)"?.*/\1/p' "$DIR/vpn-script.sh" | head -1)
SERVER="https://vpn.gmu.edu/VS-SR"   # VS-SR is a URL path, not an --authgroup
KEYCHAIN_SERVICE_PASS="vpn-pass"
YKSOFT="$HOME/yksofttoken/yksoft"
# One soft token must live on ONE machine: yksoft's counters only move forward, so a copied
# ~/.yksoft/default makes the two machines replay each other's OTPs.  A second machine sets
# GMU_OTP_HOST to the machine that holds the token and fetches each OTP from it over ssh.
OTP_HOST="${GMU_OTP_HOST:-}"
ROUTES="129.174.0.0/16 10.0.0.0/8"
PIDFILE="/var/run/openconnect-gmu.pid"
CISCO_CLI="/opt/cisco/secureclient/bin/vpn"
WRAPPER="/usr/local/libexec/gmu-openconnect"
SCRIPT_PATH="$DIR/$(basename "$0")"
# A background connect schedules a launchd job that checks the VPN every 5 minutes: it
# reconnects if openconnect has died (sleep, network change, server drop) and does a fresh
# disconnect/reconnect once the connection is 7 hours old (like vpn-script.sh), retrying every
# 60 s until it succeeds.  disconnect / -f stop it.
RECONNECT_INTERVAL=25200
RECONNECT_CHECK_INTERVAL=300
RECONNECT_RETRY_DELAY=60
RECONNECT_LABEL="local.secureclientautologin.oc-reconnect"
RECONNECT_TARGET="gui/$UID/$RECONNECT_LABEL"
RECONNECT_DIR="$HOME/Library/Application Support/SecureClientAutoLogin"
RECONNECT_PLIST="$RECONNECT_DIR/oc-reconnect.plist"
RECONNECT_LOG="$RECONNECT_DIR/oc-reconnect.log"

# pid of our openconnect: pid file (written when backgrounded), else match the command line.
oc_pid() {
    local p
    p=$(cat "$PIDFILE" 2>/dev/null || true)
    if [ -n "$p" ] && ps -p "$p" -o comm= 2>/dev/null | grep -q openconnect; then echo "$p"; return; fi
    pgrep -f "^(/opt/homebrew/bin/)?openconnect .*$SERVER" | head -1
}
running() { [ -n "$(oc_pid)" ]; }
have_wrapper() { [ -x "$WRAPPER" ] && sudo -n -l "$WRAPPER" >/dev/null 2>&1; }

connect() {
    local fg=0
    if [ "${1:-}" = "-f" ]; then fg=1; shift; fi

    [ -n "$USERNAME" ] || { echo "Error: USERNAME not set in vpn-script.sh"; exit 1; }
    if [ -z "$OTP_HOST" ]; then
        [ -x "$YKSOFT" ] || { echo "Error: yksoft not found at $YKSOFT (or set GMU_OTP_HOST)"; exit 1; }
    fi

    if [ -x "$CISCO_CLI" ] && "$CISCO_CLI" state 2>/dev/null | grep -q 'state: Connected'; then
        echo "Error: Cisco Secure Client is connected; run 'ciscod' first"; exit 1
    fi
    if running; then echo "Already connected (pid $(oc_pid))"; return 0; fi

    local use_wrapper=0
    if have_wrapper; then
        use_wrapper=1
    else
        echo "(passwordless wrapper not installed; sudo will ask for the Mac password)"
        # Ask for sudo before generating the OTP, so a failed sudo doesn't burn a token.
        sudo -v
    fi

    # Prefer the wrapper's root-only password file: it needs no Keychain, which stays locked
    # in ssh sessions (that is what made every connect ask for the login password).
    local stored=0 pw="" tok
    if [ "$use_wrapper" -eq 1 ] && sudo -n "$WRAPPER" has-password 2>/dev/null; then
        stored=1
    else
        pw=$(security find-internet-password -a "$USERNAME" -s "$KEYCHAIN_SERVICE_PASS" -w 2>/dev/null) \
            || { echo "Error: password not in Keychain (service $KEYCHAIN_SERVICE_PASS) or Keychain locked;"
                 echo "       run '$0 store-password' once to stop needing the Keychain"; exit 1; }
    fi
    if [ -n "$OTP_HOST" ]; then
        tok=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$OTP_HOST" '~/yksofttoken/yksoft' 2>/dev/null) || true
        [ -n "$tok" ] || { echo "Error: could not get an OTP from $OTP_HOST over ssh"; exit 1; }
    else
        tok=$("$YKSOFT" 2>/dev/null) || true
        [ -n "$tok" ] || { echo "Error: yksoft failed to generate an OTP"; exit 1; }
    fi

    echo "Connecting to $SERVER as $USERNAME; routes via VPN: $ROUTES $*"
    if [ "$use_wrapper" -eq 1 ]; then
        local args=(connect)
        [ "$stored" -eq 1 ] && args+=(--stored-pass)
        [ "$fg" -eq 1 ] && args+=(-f)
        if [ "$stored" -eq 1 ]; then
            printf '%s\n' "$tok" | sudo -n "$WRAPPER" "${args[@]}" "$@"
        else
            printf '%s,%s\n' "$pw" "$tok" | sudo -n "$WRAPPER" "${args[@]}" "$@"
        fi
    else
        local bg=(--background)
        [ "$fg" -eq 1 ] && bg=()
        printf '%s,%s\n' "$pw" "$tok" | sudo openconnect \
            --protocol=anyconnect --user="$USERNAME" --passwd-on-stdin --non-inter \
            --pid-file="$PIDFILE" ${bg[@]+"${bg[@]}"} \
            -s "vpn-slice $ROUTES $*" "$SERVER"
    fi
}

disconnect() {
    if ! running; then echo "Not connected"; return; fi
    if have_wrapper; then
        sudo -n "$WRAPPER" disconnect
    else
        sudo kill -INT "$(oc_pid)" && echo "Disconnecting..."
    fi
    local i
    for i in $(seq 1 20); do running || return 0; sleep 1; done
    echo "Warning: openconnect still running after 20 s"
}

stop_auto_reconnect() {
    if /bin/launchctl print "$RECONNECT_TARGET" >/dev/null 2>&1; then
        /bin/launchctl bootout "$RECONNECT_TARGET" || { echo "Error: could not stop automatic reconnect"; return 1; }
        echo "Automatic reconnect stopped"
    fi
}

start_auto_reconnect() {
    stop_auto_reconnect || return 1
    if ! have_wrapper; then
        echo "Note: automatic reconnect needs the passwordless wrapper; not scheduled"; return 0
    fi
    (umask 077; mkdir -p "$RECONNECT_DIR") && chmod 700 "$RECONNECT_DIR" || return 1
    local tmp
    tmp=$(mktemp "$RECONNECT_DIR/oc-reconnect.XXXXXX") || return 1
    if ! /usr/bin/python3 - "$tmp" "$RECONNECT_LABEL" "$SCRIPT_PATH" "$RECONNECT_CHECK_INTERVAL" \
        "$RECONNECT_LOG" "$OTP_HOST" "$@" <<'PY'
import plistlib, sys
path, label, script, interval, log, otp_host, *routes = sys.argv[1:]
env = {"PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"}
if otp_host:
    env["GMU_OTP_HOST"] = otp_host
with open(path, "wb") as f:
    plistlib.dump({
        "Label": label,
        "ProgramArguments": ["/bin/bash", script, "_reconnect", *routes],
        "StartInterval": int(interval),
        # openconnect --background forks but stays in this job's process group; without this,
        # launchd SIGTERMs it as soon as the job exits, killing every automatic reconnect.
        "AbandonProcessGroup": True,
        "ProcessType": "Background",
        "StandardOutPath": log,
        "StandardErrorPath": log,
        "EnvironmentVariables": env,
    }, f)
PY
    then rm -f "$tmp"; return 1; fi
    mv -f "$tmp" "$RECONNECT_PLIST" || { rm -f "$tmp"; return 1; }
    /bin/launchctl bootstrap "gui/$UID" "$RECONNECT_PLIST" \
        || { echo "Error: connected, but automatic reconnect could not be scheduled"; return 1; }
    echo "Automatic reconnect enabled: checked every 5 min, fresh login every 7 hours; disconnect stops it (log: $RECONNECT_LOG)"
}

auto_reconnect() {
    # Runs every RECONNECT_CHECK_INTERVAL; stays silent while the connection is healthy.
    # Not the public connect/disconnect: those manage this job.  Subshell: connect() may exit.
    if running; then
        local started age
        started=$(stat -f %m "$PIDFILE" 2>/dev/null || echo 0)   # openconnect writes it on connect
        age=$(( $(date +%s) - started ))
        [ "$age" -lt "$RECONNECT_INTERVAL" ] && return 0
        echo "[$(date '+%F %T')] Scheduled VPN reconnect (connected $((age / 60)) min)"
        disconnect || true
    elif [ -x "$CISCO_CLI" ] && "$CISCO_CLI" state 2>/dev/null | grep -q 'state: Connected'; then
        return 0   # Cisco Secure Client is in use instead; leave it alone
    else
        echo "[$(date '+%F %T')] VPN is down; reconnecting"
    fi
    until ( connect "$@" ); do
        echo "[$(date '+%F %T')] Connection failed; retrying in ${RECONNECT_RETRY_DELAY}s"
        sleep "$RECONNECT_RETRY_DELAY"
    done
    echo "[$(date '+%F %T')] Reconnected"
}

store_password() {
    have_wrapper || { echo "Error: install sudo/gmu-openconnect first (see README)"; exit 1; }
    local pw
    pw=$(security find-internet-password -a "$USERNAME" -s "$KEYCHAIN_SERVICE_PASS" -w 2>/dev/null) || pw=""
    if [ -z "$pw" ]; then
        read -r -s -p "GMU VPN password for $USERNAME (Keychain locked/missing): " pw; echo
    fi
    [ -n "$pw" ] || { echo "Error: empty password"; exit 1; }
    printf '%s\n' "$pw" | sudo -n "$WRAPPER" store-password
}

status() {
    if running; then
        echo "Connected (pid $(oc_pid))"
        netstat -rn -f inet | awk -v ifc="$(route -n get 129.174.0.1 2>/dev/null | awk '/interface/{print $2}')" \
            'NR>4 && $NF == ifc' | head -20
    else
        echo "Not connected"
    fi
    if /bin/launchctl print "$RECONNECT_TARGET" >/dev/null 2>&1; then
        echo "Automatic reconnect: enabled (checked every 5 min, fresh login every 7 hours; log: $RECONNECT_LOG)"
    else
        echo "Automatic reconnect: disabled"
    fi
}

case "${1:-}" in
    connect)
        shift
        stop_auto_reconnect
        if [ "${1:-}" = "-f" ]; then connect "$@"
        else connect "$@" && start_auto_reconnect "$@"; fi ;;
    disconnect) stop_auto_reconnect; disconnect ;;
    _reconnect) shift; auto_reconnect "$@" ;;
    status)     status ;;
    store-password) store_password ;;
    *) echo "Usage: $0 {connect [-f] [route ...]|disconnect|status|store-password}"; exit 1 ;;
esac
