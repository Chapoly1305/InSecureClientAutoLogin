#!/bin/bash
# openconnect variant of vpn-script.sh: same Keychain password + yksofttoken OTP,
# but split-tunnels only campus ranges via vpn-slice, so Tailscale (and IPv6) keep working.
#
#   ./oc-connect.sh connect [-f] [route ...]   # backgrounds by default; -f: stay in foreground
#   ./oc-connect.sh disconnect
#   ./oc-connect.sh status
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
    if running; then echo "Already connected (pid $(oc_pid))"; exit 0; fi

    local use_wrapper=0
    if have_wrapper; then
        use_wrapper=1
    else
        echo "(passwordless wrapper not installed; sudo will ask for the Mac password)"
        # Ask for sudo before generating the OTP, so a failed sudo doesn't burn a token.
        sudo -v
    fi

    local pw tok
    pw=$(security find-internet-password -a "$USERNAME" -s "$KEYCHAIN_SERVICE_PASS" -w 2>/dev/null) \
        || { echo "Error: password not found in Keychain (service $KEYCHAIN_SERVICE_PASS)"; exit 1; }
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
        [ "$fg" -eq 1 ] && args+=(-f)
        printf '%s,%s\n' "$pw" "$tok" | sudo -n "$WRAPPER" "${args[@]}" "$@"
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
}

status() {
    if running; then
        echo "Connected (pid $(oc_pid))"
        netstat -rn -f inet | awk -v ifc="$(route -n get 129.174.0.1 2>/dev/null | awk '/interface/{print $2}')" \
            'NR>4 && $NF == ifc' | head -20
    else
        echo "Not connected"
    fi
}

case "${1:-}" in
    connect)    shift; connect "$@" ;;
    disconnect) disconnect ;;
    status)     status ;;
    *) echo "Usage: $0 {connect [-f] [route ...]|disconnect|status}"; exit 1 ;;
esac
