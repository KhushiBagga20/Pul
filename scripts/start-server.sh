#!/usr/bin/env bash
#
# PUL — start-server.sh
# Launches scrcpy-server v4.1 on a connected Android device.
#
# Configuration:
#   - Video:   ENABLED (H.264, default encoder)
#   - Audio:   ENABLED (raw PCM s16le, M6.6)
#   - Control: ENABLED (M5.0)
#   - Tunnel:  ADB forward (client connects to server)
#   - Link:    USB or Wi-Fi (adb abstracts the transport away)
#
# Usage:
#   ./scripts/start-server.sh [options] [path-to-scrcpy-server-v4.1]
#
# Options:
#   -s, --serial SERIAL   Target a specific device (else auto-selected)
#   -w, --watch           Relaunch automatically on replug / session end
#       --bit-rate BPS    Video bitrate (default 2000000; raise on good Wi-Fi)
#       --max-size PX     Longest edge in pixels (default 1920)
#       --max-fps N       Cap capture frame rate (default 60)
#       --low-latency     Preset for laggy links: 1024px, 60fps, 4 Mbps
#       --no-stay-awake   Allow the device to sleep during the session
#       --no-audio        Disable audio forwarding (also untick it in PUL)
#       --audio-codec C   raw (default) | opus | aac | flac
#
# WHY --watch EXISTS (unplug/replug and "I have to restart the server"):
#   A session is torn down by THREE independent things, all outside the
#   app's control:
#
#     1. `adb forward tcp:27183 …` is bound to one transport. Unplug the
#        cable and adb deletes the rule — `adb forward --list` goes empty.
#     2. The server runs as a child of `adb shell`. When the transport
#        dies, adbd kills that process group with it.
#     3. scrcpy's server is one-shot BY DESIGN: it exits as soon as its
#        client disconnects, even if the cable never moved.
#
#   So a replug leaves no forward rule and no server process, and even a
#   clean PUL disconnect ends the server. None of that is recoverable from
#   inside PUL — it needs something to re-arm the forward and relaunch.
#   --watch is that supervisor: it re-selects the device, re-establishes
#   the forward, and relaunches, every time a session ends.
#
# Tuning for lag:
#   Fewer pixels helps far more than a lower bitrate. Halving --max-size
#   quarters the pixels the phone must encode and the Mac must decode,
#   and shrinks every frame on the wire. Try --low-latency first.
#
# For wireless, first run:
#   ./scripts/connect-wireless.sh
#
# The app connects to 127.0.0.1:LOCAL_PORT either way — `adb forward` carries
# the bytes over whichever transport (USB or TCP) the device is attached by.
#
# The scrcpy-server binary can be downloaded from:
#   https://github.com/Genymobile/scrcpy/releases/tag/v4.1
#   Asset: scrcpy-server-v4.1
#   SHA256: deacb991ed2509715160ffdc7907e47b4160eb30d1566217e9047fd5b8850cae
#
# Prerequisites:
#   - adb installed (brew install android-platform-tools)
#   - Android device connected via USB with USB Debugging enabled
#   - Device authorized (tap "Allow" on the phone if prompted)

set -euo pipefail

# ──────────────────────────────────────────────
# Configuration — pinned to scrcpy v4.1
# ──────────────────────────────────────────────

SCRCPY_VERSION="4.1"
EXPECTED_SHA256="deacb991ed2509715160ffdc7907e47b4160eb30d1566217e9047fd5b8850cae"
DEVICE_PATH="/data/local/tmp/scrcpy-server.jar"
LOCAL_PORT=27183
SOCKET_NAME="scrcpy"

# Seconds between device polls while watching.
WATCH_POLL_INTERVAL=2

# Tunables — overridable by flag or environment.
VIDEO_BIT_RATE="${PUL_BIT_RATE:-2000000}"
MAX_SIZE="${PUL_MAX_SIZE:-1920}"
MAX_FPS="${PUL_MAX_FPS:-60}"
# Hold the device awake for the session. Default on: Doze both drops the
# wireless link outright and, short of that, parks the Wi-Fi radio between
# beacons — which shows up as latency spikes. scrcpy restores the previous
# setting when the server exits.
STAY_AWAKE="${PUL_STAY_AWAKE:-true}"
# Audio (M6.6). raw = PCM s16le: no decoder needed on the Mac and no decode
# latency. ~1.5 Mbps, which is nothing on a LAN. MUST stay in step with the
# app's audioEnabled — the server accepts video → audio → control in a fixed
# order, so a mismatch transposes the sockets.
AUDIO="${PUL_AUDIO:-true}"
AUDIO_CODEC="${PUL_AUDIO_CODEC:-raw}"
DEVICE_SERIAL="${PUL_SERIAL:-}"
WATCH=0

# ──────────────────────────────────────────────
# Argument parsing
# ──────────────────────────────────────────────

SERVER_JAR=""

# Computed unconditionally (not only in the JAR auto-detect branch below) —
# also needed to locate connect-wireless.sh for reconnection.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

while [ $# -gt 0 ]; do
    case "$1" in
        -s|--serial)   DEVICE_SERIAL="${2:?--serial needs a value}"; shift 2 ;;
        -w|--watch)    WATCH=1; shift ;;
        --bit-rate)    VIDEO_BIT_RATE="${2:?--bit-rate needs a value}"; shift 2 ;;
        --max-size)    MAX_SIZE="${2:?--max-size needs a value}"; shift 2 ;;
        --max-fps)     MAX_FPS="${2:?--max-fps needs a value}"; shift 2 ;;
        --low-latency) MAX_SIZE=1024; MAX_FPS=60; VIDEO_BIT_RATE=4000000; shift ;;
        --no-stay-awake) STAY_AWAKE=false; shift ;;
        --no-audio)    AUDIO=false; shift ;;
        --audio-codec) AUDIO_CODEC="${2:?--audio-codec needs a value}"; shift 2 ;;
        -h|--help)     sed -n '2,60p' "$0"; exit 0 ;;
        -*)            echo "✗ Unknown option: $1" >&2; exit 1 ;;
        *)             SERVER_JAR="$1"; shift ;;
    esac
done

if [ -z "$SERVER_JAR" ]; then
    # Check common locations
    for candidate in \
        "$SCRIPT_DIR/../vendor/scrcpy-server-v${SCRCPY_VERSION}" \
        "$SCRIPT_DIR/scrcpy-server-v${SCRCPY_VERSION}" \
        "./scrcpy-server-v${SCRCPY_VERSION}" \
        "./vendor/scrcpy-server-v${SCRCPY_VERSION}"; do
        if [ -f "$candidate" ]; then
            SERVER_JAR="$candidate"
            break
        fi
    done
fi

# ──────────────────────────────────────────────
# Preflight checks (once)
# ──────────────────────────────────────────────

echo "╔══════════════════════════════════════╗"
echo "║  PUL — scrcpy-server v${SCRCPY_VERSION} launcher  ║"
echo "╚══════════════════════════════════════╝"
echo ""

# 1. Check adb exists
if ! command -v adb &> /dev/null; then
    echo "✗ adb not found."
    echo "  Install with: brew install android-platform-tools"
    exit 1
fi
echo "✓ adb found: $(command -v adb)"

# 2. Check the scrcpy-server JAR exists
if [ -z "$SERVER_JAR" ] || [ ! -f "$SERVER_JAR" ]; then
    echo "✗ scrcpy-server-v${SCRCPY_VERSION} not found."
    echo ""
    echo "  Download from:"
    echo "    https://github.com/Genymobile/scrcpy/releases/tag/v${SCRCPY_VERSION}"
    echo ""
    echo "  Then either:"
    echo "    - Place it at: ./vendor/scrcpy-server-v${SCRCPY_VERSION}"
    echo "    - Or pass the path: $0 /path/to/scrcpy-server-v${SCRCPY_VERSION}"
    exit 1
fi
echo "✓ Server JAR: $SERVER_JAR"

# 3. Verify SHA256 checksum
ACTUAL_SHA256=$(shasum -a 256 "$SERVER_JAR" | awk '{print $1}')
if [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
    echo "✗ SHA256 checksum mismatch!"
    echo "  Expected: $EXPECTED_SHA256"
    echo "  Got:      $ACTUAL_SHA256"
    echo "  This may not be the correct scrcpy-server v${SCRCPY_VERSION} binary."
    exit 1
fi
echo "✓ SHA256 checksum verified"

# ──────────────────────────────────────────────
# Device selection
# ──────────────────────────────────────────────

# Pick a device into DEVICE_SERIAL. Returns 1 if none usable.
#
# Pass "quiet" to suppress the help text — used while polling in watch
# mode, where "no device yet" is the normal state, not an error.
#
# Note this re-reads `adb devices` on every call rather than caching: in
# watch mode the whole point is that the device set changes underneath us.
select_device() {
    local quiet="${1:-}"
    local all count wireless wireless_count requested

    # An explicitly requested serial must not be overwritten by a previous
    # cycle's auto-selection, so keep the user's choice separate.
    requested="${PUL_SERIAL_REQUESTED:-}"

    all=$(adb devices | awk '/\tdevice$/ {print $1}')
    count=$(printf '%s\n' "$all" | grep -c . || true)

    if [ -n "$requested" ]; then
        if ! printf '%s\n' "$all" | grep -qx "$requested"; then
            if [ -z "$quiet" ]; then
                echo "✗ Device '$requested' is not attached or not authorized."
                echo ""
                adb devices
            fi
            return 1
        fi
        DEVICE_SERIAL="$requested"
        echo "✓ Device (explicit): $DEVICE_SERIAL"
        report_transport
        return 0
    fi

    if [ "$count" -eq 0 ]; then
        if [ -z "$quiet" ]; then
            echo "✗ No authorized Android device found."
            echo ""
            echo "  Over USB:"
            echo "  1. Connect your phone via USB."
            echo "  2. Enable Developer Options → USB Debugging on the phone."
            echo "  3. Tap 'Allow' on the USB debugging authorization dialog."
            echo ""
            echo "  Over Wi-Fi:"
            echo "     ./scripts/connect-wireless.sh"
            echo ""
            echo "  If the phone was connected wirelessly before, it is most"
            echo "  likely asleep — wake it (press power, unlock) and re-run."
            echo ""
            adb devices
        fi
        return 1
    fi

    if [ "$count" -eq 1 ]; then
        DEVICE_SERIAL=$(printf '%s\n' "$all" | head -1)
        echo "✓ Device found: $DEVICE_SERIAL"
        report_transport
        return 0
    fi

    # Several attached. A phone bootstrapped for Wi-Fi shows up TWICE while
    # the cable is still in: once by USB serial, once as host:port. Picking
    # the first arbitrarily would silently mirror over USB when the user
    # asked for wireless, so prefer the wireless entry deliberately.
    wireless=$(printf '%s\n' "$all" | grep ':' || true)
    wireless_count=$(printf '%s\n' "$wireless" | grep -c . || true)

    if [ "$wireless_count" -eq 1 ]; then
        DEVICE_SERIAL=$(printf '%s\n' "$wireless" | head -1)
        echo "✓ Device found: $DEVICE_SERIAL (wireless — preferred over USB)"
        report_transport
        return 0
    fi

    if [ -z "$quiet" ]; then
        echo "✗ Multiple devices attached; cannot choose automatically."
        echo ""
        printf '    %s\n' $all
        echo ""
        echo "  Pick one with:  $0 --serial SERIAL"
    fi
    return 1
}

# Report the transport so USB-vs-Wi-Fi is never a surprise.
report_transport() {
    case "$DEVICE_SERIAL" in
        *:*) echo "✓ Transport: Wi-Fi (adb over TCP)" ;;
        *)   echo "✓ Transport: USB" ;;
    esac
}

# Try the wireless recovery in connect-wireless.sh before giving up.
# adbd keeps listening across a dropped link, so a device that vanished
# from `adb devices` is often still reachable at its last address.
try_wireless_recovery() {
    local reconnect_script="$SCRIPT_DIR/connect-wireless.sh"
    local reconnected=""

    [ -f "$reconnect_script" ] || return 1

    # shellcheck source=connect-wireless.sh
    source "$reconnect_script"
    reconnected=$(try_remembered_reconnect || true)

    [ -n "$reconnected" ] || return 1
    echo "✓ Reconnected: $reconnected"
    DEVICE_SERIAL="$reconnected"
    report_transport
    return 0
}

# ──────────────────────────────────────────────
# Session
# ──────────────────────────────────────────────

# Push the server, arm the forward, and run one session in the foreground.
# Returns when the server exits — which happens on unplug, on PUL
# disconnecting, or on Ctrl+C.
run_session() {
    echo ""
    echo "→ Pushing server to device..."
    adb -s "$DEVICE_SERIAL" push "$SERVER_JAR" "$DEVICE_PATH" || return 1

    # The forward is per-transport and is destroyed with the device, so it
    # must be re-armed for every session, not just the first.
    echo "→ Setting up ADB port forwarding (localhost:${LOCAL_PORT} → localabstract:${SOCKET_NAME})..."
    adb -s "$DEVICE_SERIAL" forward "tcp:${LOCAL_PORT}" "localabstract:${SOCKET_NAME}" || return 1

    echo "→ Launching scrcpy-server v${SCRCPY_VERSION}..."
    echo "  Config: video=on, audio=${AUDIO}, control=on, tunnel_forward=true, stay_awake=${STAY_AWAKE}"
    echo "  Video:  bit_rate=${VIDEO_BIT_RATE}, max_size=${MAX_SIZE}, max_fps=${MAX_FPS}"
    echo ""
    echo "  The server is now running. Start PUL on your Mac."
    echo "  Press Ctrl+C to stop the server."
    echo ""

    # Launch the server.
    # Arguments verified against scrcpy v4.1 source:
    #   - server.c: execute_server() builds this command line
    #   - develop.md: documents the CLASSPATH + app_process pattern
    #   - First arg after Server class: version string (must match exactly)
    #   - Key=value params: audio=false, control=false, tunnel_forward=true
    #   - video is true by default (omitted = enabled)
    #   - scid=-1 means use default socket name "scrcpy" (no suffix)
    #   - log_level=info for useful diagnostics
    adb -s "$DEVICE_SERIAL" shell \
        "CLASSPATH=${DEVICE_PATH} app_process / com.genymobile.scrcpy.Server ${SCRCPY_VERSION} \
        log_level=info \
        audio=${AUDIO} \
        audio_codec=${AUDIO_CODEC} \
        control=true \
        tunnel_forward=true \
        video_bit_rate=${VIDEO_BIT_RATE} \
        max_size=${MAX_SIZE} \
        max_fps=${MAX_FPS} \
        stay_awake=${STAY_AWAKE}"
}

# Supervise: relaunch every time a session ends, and wait out any gap
# where no device is attached.
run_watch() {
    local waiting=0

    trap 'echo ""; echo "→ Watch stopped."; exit 0' INT TERM

    echo ""
    echo "→ Watch mode. The server relaunches automatically when a session"
    echo "  ends or the device reconnects. Press Ctrl+C to stop."

    while true; do
        if select_device quiet; then
            waiting=0
            # A failed session (device yanked mid-push) is normal here.
            run_session || true
            echo ""
            echo "→ Session ended. Re-arming…"
            echo ""
            sleep 1
        else
            if [ "$waiting" -eq 0 ]; then
                echo ""
                echo "→ Waiting for a device… (Ctrl+C to stop)"
                waiting=1
            fi
            sleep "$WATCH_POLL_INTERVAL"
        fi
    done
}

# ──────────────────────────────────────────────
# Main
# ──────────────────────────────────────────────

# Preserve an explicitly requested serial across re-selection cycles.
export PUL_SERIAL_REQUESTED="$DEVICE_SERIAL"

if [ "$WATCH" -eq 1 ]; then
    run_watch
else
    # Probe quietly first: if the wireless recovery below succeeds, the
    # "no device found" help text would have been misleading noise.
    if ! select_device quiet; then
        if ! try_wireless_recovery; then
            select_device   # re-run loudly, purely to print the guidance
            exit 1
        fi
    fi
    run_session
fi
