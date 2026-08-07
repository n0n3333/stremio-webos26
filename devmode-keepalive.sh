#!/usr/bin/env bash
#
# Resets the webOS Dev Mode session timer back to 1000 hours.
#
# Dev Mode expires 1000 hours after activation, and when it does the TV removes
# every sideloaded app. Run this on a schedule and the countdown never gets close.
#
# Usage:
#   DEVMODE_TOKEN=<64-char token> ./devmode-keepalive.sh
#   ./devmode-keepalive.sh                 # reads token from ~/.config/webos/devmode_token
#
# Get your token once (Dev Mode must be on, Key Server on, device registered):
#   ares-novacom --device tv --run "cat /var/luna/preferences/devmode_enabled"
#
set -euo pipefail

TOKEN_FILE="${DEVMODE_TOKEN_FILE:-$HOME/.config/webos/devmode_token}"
TOKEN="${DEVMODE_TOKEN:-}"

if [ -z "$TOKEN" ] && [ -f "$TOKEN_FILE" ]; then
    TOKEN="$(tr -d '\r\n ' < "$TOKEN_FILE")"
fi

if [ -z "$TOKEN" ]; then
    echo "ERROR: no token. Set DEVMODE_TOKEN or create $TOKEN_FILE" >&2
    exit 1
fi

API="https://developer.lge.com/secure"

reset=$(curl -fsS --max-time 30 "$API/ResetDevModeSession.dev?sessionToken=$TOKEN")
remaining=$(curl -fsS --max-time 30 "$API/CheckDevModeSession.dev?sessionToken=$TOKEN")

# Both endpoints answer {"result":"...","errorCode":"200","errorMsg":"..."}.
# For Check, errorMsg carries the remaining time as HHH:MM:SS.
left=$(printf '%s' "$remaining" | sed -n 's/.*"errorMsg":"\([^"]*\)".*/\1/p')

case "$reset" in
    *'"result":"success"'*)
        echo "$(date '+%F %T') dev mode session reset, ${left:-unknown} left"
        ;;
    *)
        echo "$(date '+%F %T') reset FAILED: $reset" >&2
        exit 1
        ;;
esac
