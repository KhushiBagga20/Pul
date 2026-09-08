#!/usr/bin/env bash
#
# PUL — start.sh
# Convenience wrapper: starts the scrcpy server in --watch mode.
# Run from anywhere — the script resolves its own location.
#

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

exec "$SCRIPT_DIR/scripts/start-server.sh" --watch "$@"
