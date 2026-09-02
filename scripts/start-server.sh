#!/usr/bin/env bash
#
# PUL — start-server.sh
# Launches scrcpy-server v4.1 on a connected Android device.
#
# Configuration:
#   - Video:   ENABLED (H.264, default encoder)
#   - Audio:   DISABLED
#   - Control: ENABLED (M5.0)
#   - Tunnel:  ADB forward (client connects to server)
#
# Usage:
#   ./scripts/start-server.sh [path-to-scrcpy-server-v4.1]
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

# Server JAR path: first argument, or look in common locations
SERVER_JAR="${1:-}"
if [ -z "$SERVER_JAR" ]; then
    # Check common locations
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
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
# Preflight checks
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

# 2. Check for an authorized device
DEVICE_COUNT=$(adb devices | grep -cw "device$" || true)
if [ "$DEVICE_COUNT" -eq 0 ]; then
    echo "✗ No authorized Android device found."
    echo ""
    echo "  Troubleshooting:"
    echo "  1. Connect your phone via USB."
    echo "  2. Enable Developer Options → USB Debugging on the phone."
    echo "  3. Tap 'Allow' on the USB debugging authorization dialog."
    echo "  4. Run 'adb devices' to verify."
    echo ""
    adb devices
    exit 1
fi

DEVICE_SERIAL=$(adb devices | grep -w "device$" | head -1 | awk '{print $1}')
echo "✓ Device found: $DEVICE_SERIAL"

# 3. Check the scrcpy-server JAR exists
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

# 4. Verify SHA256 checksum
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
# Push, forward, launch
# ──────────────────────────────────────────────

echo ""
echo "→ Pushing server to device..."
adb -s "$DEVICE_SERIAL" push "$SERVER_JAR" "$DEVICE_PATH"

echo "→ Setting up ADB port forwarding (localhost:${LOCAL_PORT} → localabstract:${SOCKET_NAME})..."
adb -s "$DEVICE_SERIAL" forward "tcp:${LOCAL_PORT}" "localabstract:${SOCKET_NAME}"

echo "→ Launching scrcpy-server v${SCRCPY_VERSION}..."
echo "  Config: video=on, audio=off, control=on, tunnel_forward=true"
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
    audio=false \
    control=true \
    tunnel_forward=true \
    video_bit_rate=2000000 \
    max_size=1920"
