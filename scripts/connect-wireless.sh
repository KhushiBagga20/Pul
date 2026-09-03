#!/usr/bin/env bash
#
# PUL — connect-wireless.sh
# Puts the Android device on adb-over-Wi-Fi so PUL can mirror without a cable.
#
# Why this is all that wireless requires:
#   PUL always connects to 127.0.0.1:27183 and lets `adb forward` carry the
#   bytes to the device's localabstract:scrcpy socket. adb does not care
#   whether its transport is USB or TCP, so once the device is reachable
#   over Wi-Fi, nothing in the app changes.
#
# Usage:
#   ./scripts/connect-wireless.sh                  Bootstrap from USB (auto-detects IP)
#   ./scripts/connect-wireless.sh 192.168.1.42     Connect to a known IP (port 5555)
#   ./scripts/connect-wireless.sh 192.168.1.42:5555
#   ./scripts/connect-wireless.sh --pair IP:PORT CODE   Android 11+ pairing (no USB)
#   ./scripts/connect-wireless.sh --off            Revert the device to USB-only
#
# SECURITY NOTE:
#   `adb tcpip` makes adbd listen on a TCP port reachable by anything on the
#   same network — no authentication beyond the existing adb key. Only do this
#   on a network you trust, and run `--off` when you are done.
#
# Prerequisites:
#   - Mac and phone on the SAME Wi-Fi network
#   - For the USB bootstrap: the phone plugged in and authorized once
#   - For --pair: Developer Options -> Wireless debugging -> Pair device with code
#

set -euo pipefail

TCPIP_PORT=5555
CONNECT_RETRIES=10
CONNECT_RETRY_DELAY=1
IP_RESOLVE_RETRIES=8
IP_RESOLVE_DELAY=1
# Seconds to wait on the TCP liveness probe before giving up on an attempt.
PROBE_TIMEOUT=2

# ──────────────────────────────────────────────
# Helpers
# ──────────────────────────────────────────────

die() { echo "✗ $*" >&2; exit 1; }

# macOS nc supports -G (connect timeout); some other builds do not.
#
# BUG THIS WORKS AROUND: BSD `nc -h` exits 1 (it is usage output, not a
# success path). Under `set -o pipefail` — active for this whole script —
# `nc -h 2>&1 | grep -q -- '-G'` reports pipeline FAILURE even when grep
# finds the match, because pipefail surfaces nc's own nonzero exit. That
# silently defeated detection every time, permanently falling back to the
# unbounded `-w`-only probe this function exists to avoid (~50s per dead
# host instead of ~2s). Capturing nc's output first, outside any pipe,
# decouples the grep result from nc's own exit code.
NC_CONNECT_FLAG=""
detect_nc_flags() {
    local help_text
    help_text=$(nc -h 2>&1 || true)
    if printf '%s' "$help_text" | grep -q -- '-G'; then
        NC_CONNECT_FLAG="-G $PROBE_TIMEOUT"
    fi
}

require_adb() {
    command -v adb >/dev/null 2>&1 \
        || die "adb not found. Install with: brew install android-platform-tools"
}

# Serials of devices in the "device" (authorized) state.
# Wireless serials contain a colon (host:port); USB serials do not.
list_devices() { adb devices | awk '/\tdevice$/ {print $1}'; }
list_usb_devices()      { list_devices | grep -v ':' || true; }
list_wireless_devices() { list_devices | grep ':'    || true; }

# Read the device's Wi-Fi address. `ip route` is used rather than `ip addr`
# because it reports the source address actually used for the wlan0 subnet.
device_wifi_ip() {
    local serial="$1" ip
    # `ip route` reports the source address actually used for the wlan0 subnet.
    ip=$(adb -s "$serial" shell ip route 2>/dev/null \
         | awk '/wlan0/ && /src/ {for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}' \
         | tr -d '\r')
    # Fall back to the interface address if no route is present yet.
    if [ -z "$ip" ]; then
        ip=$(adb -s "$serial" shell ip -f inet addr show wlan0 2>/dev/null \
             | awk '/inet /{sub(/\/.*/, "", $2); print $2; exit}' \
             | tr -d '\r')
    fi
    [ -n "$ip" ] || return 1
    echo "$ip"
}

# Resolve the Wi-Fi address, retrying while the device settles.
#
# `adb wait-for-device` returns as soon as adbd accepts connections, which is
# earlier than the shell being usable. Immediately after a tcpip restart the
# first few `ip route` calls come back empty, so a single read is not enough.
device_wifi_ip_settled() {
    local serial="$1" i ip
    for ((i = 1; i <= IP_RESOLVE_RETRIES; i++)); do
        ip=$(device_wifi_ip "$serial" 2>/dev/null || true)
        if [ -n "${ip:-}" ]; then
            echo "$ip"
            return 0
        fi
        sleep "$IP_RESOLVE_DELAY"
    done
    return 1
}

# Drop a wireless entry that adb still lists but can no longer reach.
# A stale entry from an expired DHCP lease will otherwise shadow a fresh one.
prune_unreachable_wireless() {
    local target
    while read -r target; do
        [ -n "$target" ] || continue
        if ! verify_connection "$target"; then
            echo "→ Dropping stale entry $target"
            adb disconnect "$target" >/dev/null 2>&1 || true
        fi
    done <<< "$(list_wireless_devices)"
}

# `adb connect` exits 0 even when it failed, so verify with a real command.
verify_connection() {
    local target="$1"
    adb -s "$target" shell true >/dev/null 2>&1
}

# Fast liveness probe.
#
# `adb connect` against a sleeping phone blocks on the OS TCP timeout, which
# is over a minute on macOS. Probing the port first with a short deadline
# turns a multi-minute failure into a couple of seconds, and costs nothing
# when the device IS up.
port_reachable() {
    local target="$1" host port
    host="${target%:*}"
    port="${target##*:}"
    [ -n "$host" ] && [ -n "$port" ] || return 1

    # Without nc there is no cheap probe. Report reachable so the caller
    # still tries adb -- slow, but never a false "unreachable".
    command -v nc >/dev/null 2>&1 || return 0

    # -G bounds CONNECTION establishment; -w only bounds the idle/read phase.
    # Against a host that is simply not answering, -w alone does not help --
    # the connect sits on the kernel's ~75s timeout. Measured: `nc -z -w 2`
    # took 50s, `nc -z -G 2` took 2.0s.
    if [ -n "$NC_CONNECT_FLAG" ]; then
        nc -z $NC_CONNECT_FLAG -w "$PROBE_TIMEOUT" "$host" "$port" >/dev/null 2>&1
    else
        nc -z -w "$PROBE_TIMEOUT" "$host" "$port" >/dev/null 2>&1
    fi
}

connect_with_retries() {
    local target="$1" retries="${2:-$CONNECT_RETRIES}" i
    for ((i = 1; i <= retries; i++)); do
        # Skip the expensive adb call while nothing is listening.
        if port_reachable "$target"; then
            adb connect "$target" >/dev/null 2>&1 || true
            if verify_connection "$target"; then
                return 0
            fi
        fi
        sleep "$CONNECT_RETRY_DELAY"
    done
    return 1
}

# ──────────────────────────────────────────────
# Remembered device
#
# adbd keeps listening on the TCP port until the phone reboots or `adb usb`
# runs, so a dropped link (screen sleep, Wi-Fi blip) does NOT need another
# USB bootstrap — it only needs the address retried. Remembering the last
# good target is what makes that possible with the cable already put away.
# The MAC is kept too, so a new DHCP lease can be found by scanning.
# ──────────────────────────────────────────────

STATE_DIR="${HOME}/.pul"
STATE_FILE="${STATE_DIR}/last-wireless"

save_last_device() {
    mkdir -p "$STATE_DIR" 2>/dev/null || return 0
    printf '%s\n%s\n' "$1" "${2:-}" > "$STATE_FILE" 2>/dev/null || true
}

last_device_target() { [ -f "$STATE_FILE" ] && sed -n 1p "$STATE_FILE" 2>/dev/null || true; }
last_device_mac()    { [ -f "$STATE_FILE" ] && sed -n 2p "$STATE_FILE" 2>/dev/null || true; }

# The phone's Wi-Fi MAC (per-SSID randomised, but stable for that network).
device_wifi_mac() {
    adb -s "$1" shell dumpsys wifi 2>/dev/null \
        | grep -oE 'MAC: [0-9a-fA-F:]{11,17}' | head -1 | awk '{print $2}' | tr -d '\r'
}

# macOS `arp` prints MACs without leading zeros (4:95:e6:… not 04:95:e6:…),
# so both sides must be normalised before comparing.
normalise_mac() {
    printf '%s' "$1" | tr 'A-Z' 'a-z' | awk -F: '{
        out = ""
        for (i = 1; i <= NF; i++) {
            octet = $i
            sub(/^0+/, "", octet)
            if (octet == "") octet = "0"
            out = (out == "" ? octet : out ":" octet)
        }
        print out
    }'
}

# Find the phone's current address by sweeping the local /24 and matching
# its MAC in the ARP table. Recovers from a changed DHCP lease.
discover_by_mac() {
    local mac="$1" myip base want i found
    [ -n "$mac" ] || return 1

    myip=$(ipconfig getifaddr en0 2>/dev/null) || return 1
    [ -n "$myip" ] || return 1
    base="${myip%.*}"
    want=$(normalise_mac "$mac")

    # Populate the ARP cache. A sleeping phone will not answer, so this only
    # helps when the device is awake but has moved address.
    for i in $(seq 1 254); do
        ping -c 1 -W 1 -t 1 "$base.$i" >/dev/null 2>&1 &
    done
    wait 2>/dev/null || true

    found=$(arp -an 2>/dev/null | while read -r line; do
        entry_ip=$(printf '%s' "$line" | sed -n 's/.*(\([0-9.]*\)).*/\1/p')
        entry_mac=$(printf '%s' "$line" | awk '{for(i=1;i<=NF;i++) if ($i ~ /^[0-9a-fA-F]{1,2}(:[0-9a-fA-F]{1,2}){5}$/) {print $i; exit}}')
        [ -n "$entry_ip" ] && [ -n "$entry_mac" ] || continue
        if [ "$(normalise_mac "$entry_mac")" = "$want" ]; then
            printf '%s' "$entry_ip"
            break
        fi
    done)

    [ -n "$found" ] || return 1
    printf '%s' "$found"
}

# The adb server caches per-transport state and can wedge after a tcpip
# switch: the phone's port is genuinely reachable (nc connects fine) but
# `adb connect` still reports "No route to host". Restarting the server
# clears it. This is the single most common wireless-bootstrap failure.
restart_adb_server() {
    adb kill-server >/dev/null 2>&1 || true
    sleep 1
    adb start-server >/dev/null 2>&1 || true
}

print_success() {
    local target="$1" model mac
    model=$(adb -s "$target" shell getprop ro.product.model 2>/dev/null | tr -d '\r')

    # Remember this device so a later drop can reconnect without USB.
    mac=$(device_wifi_mac "$target" || true)
    save_last_device "$target" "${mac:-}"
    echo ""
    echo "✓ Wireless device ready: $target${model:+  ($model)}"
    echo ""
    echo "  You can unplug the USB cable now."
    echo ""
    echo "  Next:"
    echo "    ./scripts/start-server.sh"
    echo ""
    echo "  When you are done, close the debugging port with:"
    echo "    ./scripts/connect-wireless.sh --off"
    echo ""
    echo "  Note: Android's Doze mode stops the phone answering inbound"
    echo "  connections when the screen has been off for a while, which drops"
    echo "  the wireless link. Wake the phone before connecting; if adb stops"
    echo "  reaching it, re-run this script."
}

# ──────────────────────────────────────────────
# Shared reconnection logic
# ──────────────────────────────────────────────

# Reconnect to the last-known wireless device with NO USB fallback and no
# banner output. This is the piece both entry points actually need:
#   - mode_bootstrap uses it before asking for a cable.
#   - start-server.sh sources this file and calls it directly, so starting
#     the server can recover from a dropped Wi-Fi link on its own instead
#     of failing immediately because `adb devices` came up empty.
#
# adbd keeps listening on its TCP port across a screen-sleep or Wi-Fi blip
# (it only stops at reboot or `adb usb`), so a drop is normally recoverable
# without touching the cable at all — it just needs the address retried,
# the adb server unwedged, or the new DHCP lease found.
#
# Progress goes to stderr; the reconnected target (only) goes to stdout,
# so callers can capture it with $(...) without swallowing the log lines.
# Prints nothing and returns 1 if there is no remembered device or it
# could not be reached.
try_remembered_reconnect() {
    local remembered remembered_mac rediscovered

    detect_nc_flags  # idempotent — needed if called before the CLI entry point runs it

    remembered=$(last_device_target)
    [ -n "$remembered" ] || return 1

    # Braced ${remembered} deliberately: macOS's bash (3.2.57, frozen since
    # 2007) mis-lexes an unbraced $name immediately followed by a multibyte
    # UTF-8 character under a UTF-8 locale (e.g. LANG=en_US.UTF-8, Terminal
    # .app's default) — it folds the character's lead byte into the
    # variable name, so "$remembered…" is looked up as a variable literally
    # named "remembered…", which is unset and kills the script under
    # `set -u`. Braces give the lexer an unambiguous stop, sidestepping the
    # bug regardless of locale. Reproduced and confirmed against /bin/bash.
    echo "→ No device attached. Retrying remembered device ${remembered}…" >&2
    if connect_with_retries "$remembered" 3; then
        save_last_device "$remembered" "$(device_wifi_mac "$remembered" 2>/dev/null || true)"
        echo "$remembered"
        return 0
    fi

    restart_adb_server
    if connect_with_retries "$remembered" 3; then
        save_last_device "$remembered" "$(device_wifi_mac "$remembered" 2>/dev/null || true)"
        echo "$remembered"
        return 0
    fi

    # Unreachable at that address — it may simply have moved.
    remembered_mac=$(last_device_mac)
    if [ -n "$remembered_mac" ]; then
        echo "→ Not at that address. Scanning the network for the device…" >&2
        rediscovered=$(discover_by_mac "$remembered_mac" || true)
        if [ -n "${rediscovered:-}" ]; then
            echo "✓ Found device at $rediscovered" >&2
            if connect_with_retries "$rediscovered:$TCPIP_PORT" 5; then
                save_last_device "$rediscovered:$TCPIP_PORT" "$remembered_mac"
                echo "$rediscovered:$TCPIP_PORT"
                return 0
            fi
        else
            echo "   Device did not answer the scan." >&2
        fi
    fi

    return 1
}

# ──────────────────────────────────────────────
# Modes
# ──────────────────────────────────────────────

mode_off() {
    local wireless usb
    wireless=$(list_wireless_devices)

    if [ -n "$wireless" ]; then
        while read -r target; do
            [ -n "$target" ] || continue
            echo "→ Disconnecting $target"
            adb disconnect "$target" >/dev/null 2>&1 || true
        done <<< "$wireless"
    fi

    # Return adbd to USB-only so the TCP port stops listening.
    usb=$(list_usb_devices | head -1)
    if [ -n "$usb" ]; then
        echo "→ Restarting adbd in USB mode on $usb"
        adb -s "$usb" usb >/dev/null 2>&1 \
            || echo "  (device was already USB-only)"
        echo "✓ Wireless debugging port closed."
    else
        echo "✓ Wireless connections dropped."
        echo "  Note: adbd may still be listening on the phone. Plug in over USB"
        echo "  and re-run --off to fully close the port, or toggle Wireless"
        echo "  debugging off on the device."
    fi
}

mode_pair() {
    local pair_target="$1" code="$2" host connect_target

    echo "→ Pairing with $pair_target"
    if ! adb pair "$pair_target" "$code"; then
        die "Pairing failed. Check the address and code on the phone
  (Developer Options → Wireless debugging → Pair device with code).
  The pairing code is single-use — generate a fresh one and retry."
    fi

    # The pairing port is NOT the connection port. The connection port is
    # shown on the Wireless debugging main screen.
    host="${pair_target%%:*}"
    echo ""
    echo "→ Paired. Now connecting…"
    echo "  The connection port differs from the pairing port — it is shown"
    echo "  on the phone's Wireless debugging screen."
    read -r -p "  Connection port for $host: " connect_port

    [ -n "${connect_port:-}" ] || die "No port given."
    connect_target="$host:$connect_port"

    connect_with_retries "$connect_target" \
        || die "Could not reach $connect_target after pairing."

    print_success "$connect_target"
}

# Connect to an address that is already listening (device previously
# bootstrapped, or Wireless debugging already on).
mode_direct() {
    local target="$1"
    [[ "$target" == *:* ]] || target="$target:$TCPIP_PORT"

    echo "→ Connecting to $target"
    if ! connect_with_retries "$target"; then
        echo "→ Connect failed. Restarting the adb server and retrying…"
        restart_adb_server
    fi
    connect_with_retries "$target" || die "Could not reach $target.

  Check that:
    - The phone is on the same Wi-Fi network as this Mac
    - Wireless debugging is enabled on the phone, or the device was
      bootstrapped over USB (run this script with no arguments)
    - The IP is current — phones get new DHCP leases"

    print_success "$target"
}

# Full bootstrap: USB -> tcpip mode -> Wi-Fi.
mode_bootstrap() {
    local usb_devices usb_count serial ip target existing

    # Already wireless and reachable? Nothing to do.
    existing=$(list_wireless_devices | head -1)
    if [ -n "$existing" ] && verify_connection "$existing"; then
        echo "✓ Already connected wirelessly: $existing"
        print_success "$existing"
        return 0
    fi

    # Clear entries left over from an old lease before making a new one.
    prune_unreachable_wireless

    # Nothing live. Before asking for a cable, retry the remembered device —
    # see try_remembered_reconnect() for why this recovers most drops.
    local reconnected had_remembered
    had_remembered=$(last_device_target)
    reconnected=$(try_remembered_reconnect || true)
    if [ -n "$reconnected" ]; then
        print_success "$reconnected"
        return 0
    fi

    usb_devices=$(list_usb_devices)
    usb_count=$(printf '%s\n' "$usb_devices" | grep -c . || true)

    if [ "$usb_count" -eq 0 ]; then
        if [ -n "$had_remembered" ]; then
            die "Could not reach the phone, and no USB device to fall back on.

  Most likely the phone is simply asleep. Android stops answering inbound
  connections when the screen has been off for a while, so:

    1. WAKE THE PHONE (press power, unlock it), then re-run:
         ./scripts/connect-wireless.sh

  If that still fails:
    2. Confirm it is on the same Wi-Fi network as this Mac
    3. Reboot clears the TCP port setting — re-bootstrap over USB
    4. Or pair without a cable:
         ./scripts/connect-wireless.sh --pair IP:PORT CODE"
        fi

        die "No USB device found to bootstrap from.

  Either:
    1. Plug the phone in (with USB debugging authorized) and re-run, or
    2. Use Android 11+ pairing, which needs no cable:
         ./scripts/connect-wireless.sh --pair IP:PORT CODE
       (Developer Options -> Wireless debugging -> Pair device with code)"
    fi

    if [ "$usb_count" -gt 1 ]; then
        echo "Multiple USB devices attached:" >&2
        printf '  %s\n' $usb_devices >&2
        die "Disconnect the others, or pass an IP explicitly."
    fi

    serial=$(printf '%s\n' "$usb_devices" | head -1)
    echo "✓ USB device: $serial"

    echo "-> Restarting adbd in TCP mode on port $TCPIP_PORT..."
    adb -s "$serial" tcpip "$TCPIP_PORT" >/dev/null 2>&1 \
        || die "adb tcpip failed."

    # Read the address AFTER adbd restarts, not before.
    #
    # adbd drops off the bus while restarting, and the phone may pick up a
    # different DHCP lease across that window. Reading first and connecting
    # second is a real race: it produces a valid-looking IP that nothing
    # answers on, which surfaces as a misleading "No route to host".
    adb -s "$serial" wait-for-device 2>/dev/null || true

    ip=$(device_wifi_ip_settled "$serial") \
        || die "Device has no wlan0 address - connect the phone to Wi-Fi first."
    echo "✓ Device Wi-Fi address: $ip"

    target="$ip:$TCPIP_PORT"
    echo "-> Connecting to $target..."
    if connect_with_retries "$target"; then
        print_success "$target"
        return 0
    fi

    # The adb server has been running across the transport switch and is
    # very likely holding stale state. Clear it before blaming the network.
    echo "-> Connect failed. Restarting the adb server and retrying..."
    restart_adb_server
    if connect_with_retries "$target"; then
        print_success "$target"
        return 0
    fi

    # Still unreachable: the lease may have moved again while we retried.
    echo "-> Unreachable. Re-checking the device address..."
    local ip_retry
    ip_retry=$(device_wifi_ip_settled "$serial" || true)

    if [ -n "${ip_retry:-}" ] && [ "$ip_retry" != "$ip" ]; then
        echo "✓ Address changed: $ip -> $ip_retry"
        target="$ip_retry:$TCPIP_PORT"
        echo "-> Connecting to $target..."
        if connect_with_retries "$target"; then
            print_success "$target"
            return 0
        fi
    fi

    die "adbd restarted but $target is unreachable.

  Check, in order:
    0. Is the port actually reachable? If this succeeds, the network is
       fine and the adb server is at fault - re-run this script:
         nc -z -v -w 5 ${ip} ${TCPIP_PORT}
    1. Stale address. Confirm the phone's current IP:
         adb -s $serial shell ip route
    2. Same network. This Mac is on:
         $(ipconfig getifaddr en0 2>/dev/null || echo 'unknown')
       The phone must be on the same subnet.
    3. Client isolation. Test whether the phone can reach this Mac:
         adb -s $serial shell ping -c 2 $(ipconfig getifaddr en0 2>/dev/null || echo '<mac-ip>')
       If that fails, the router has AP/client isolation enabled."
}

# ──────────────────────────────────────────────
# Entry point
# ──────────────────────────────────────────────
#
# Guarded so start-server.sh can `source` this file to reuse
# try_remembered_reconnect() without triggering this script's own CLI.
#
# `(return 0 2>/dev/null)` is the standard bash sourcing test: `return` only
# succeeds when the current call frame is a sourced script (or a function).
# The straightforward `[ "${BASH_SOURCE[0]}" = "${0}" ]` check looks
# equivalent but is not safe here: under `set -u`, invoked via `bash -c`
# with no backing script file, BASH_SOURCE can be an empty array, and
# `${BASH_SOURCE[0]}` then aborts with "parameter not set" instead of
# comparing. This test never touches that array.
if ! (return 0 2>/dev/null); then

require_adb
detect_nc_flags

echo "╔══════════════════════════════════════╗"
echo "║  PUL — wireless adb setup            ║"
echo "╚══════════════════════════════════════╝"
echo ""

case "${1:-}" in
    --off)
        mode_off
        ;;
    --pair)
        [ $# -ge 3 ] || die "Usage: $0 --pair IP:PORT CODE"
        mode_pair "$2" "$3"
        ;;
    -h|--help)
        sed -n '2,30p' "$0"
        ;;
    "")
        mode_bootstrap
        ;;
    -*)
        die "Unknown option: $1 (try --help)"
        ;;
    *)
        mode_direct "$1"
        ;;
esac

fi  # BASH_SOURCE guard
