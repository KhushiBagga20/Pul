#!/usr/bin/env bash
#
# PUL Device — pul-device-forward.sh
#
# Points the Mac's loopback at the PUL Device app's listener on the phone.
#
#   Mac 127.0.0.1:2740  ──adb──►  phone 127.0.0.1:2740
#
# This is the whole transport story for v1. adb carries the bytes over
# whichever link the device happens to be attached by, so USB and Wi-Fi are
# the same code path — exactly as they are for PUL.
#
# PUL uses port 27183; PUL Device uses 2740. They are siblings, not
# alternatives, and both can be connected at once.
#
# Usage:
#   ./scripts/pul-device-forward.sh [-s SERIAL] [--off]

set -euo pipefail

PORT=2740
SERIAL=""
MODE=on

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s|--serial) SERIAL="$2"; shift 2 ;;
        --off)       MODE=off; shift ;;
        -h|--help)   sed -n '2,20p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

adb_cmd=(adb)
[[ -n "$SERIAL" ]] && adb_cmd+=(-s "$SERIAL")

if ! command -v adb >/dev/null 2>&1; then
    echo "adb not found — brew install android-platform-tools" >&2
    exit 1
fi

if [[ "$MODE" == off ]]; then
    "${adb_cmd[@]}" forward --remove "tcp:$PORT" 2>/dev/null || true
    echo "Removed forward tcp:$PORT"
    exit 0
fi

if ! "${adb_cmd[@]}" get-state >/dev/null 2>&1; then
    echo "No device. Plug the phone in (or run scripts/connect-wireless.sh) and" >&2
    echo "make sure USB debugging is enabled." >&2
    exit 1
fi

# Re-arming is idempotent: adb replaces an existing rule for the same port.
"${adb_cmd[@]}" forward "tcp:$PORT" "tcp:$PORT"

echo "Forward armed:  127.0.0.1:$PORT  ->  phone 127.0.0.1:$PORT"
echo
echo "Next:"
echo "  1. Open PUL Device on the phone (it must be in the foreground)."
echo "  2. Press Connect in PUL Device on the Mac."
