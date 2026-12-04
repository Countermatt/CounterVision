#!/bin/zsh
# Wraps spike-tap in a minimal .app bundle so macOS shows the "System Audio Recording" permission
# prompt for *this* app (a bare binary run from Terminal would be attributed to Terminal).
# Usage: Scripts/run-tap.sh --selftest | --list | --app rekordbox [--device FLX4] [--seconds 30]
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product spike-tap >/dev/null 2>&1
APP=Spikes/output/SpikeTap.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/spike-tap "$APP/Contents/MacOS/spike-tap"
cp Spikes/tap/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null 2>&1
LOG=Spikes/output/tap.log
: > "$LOG"
# -W: wait until it exits; output goes to a log file (works with or without a terminal)
open -W -n --stdout "$LOG" --stderr "$LOG" "$APP" --args "$@" &
OPEN_PID=$!
tail -f "$LOG" &
TAIL_PID=$!
trap 'kill $TAIL_PID 2>/dev/null || true' EXIT
STATUS=0
wait $OPEN_PID || STATUS=$?
sleep 0.3
if [[ $STATUS -ne 0 ]]; then
  echo "Could not launch SpikeTap.app via LaunchServices (status $STATUS, cause unknown)."
  echo "1) Check for a pending 'SpikeTap' permission prompt and answer it, then retry."
  echo "2) Plan B: run the binary directly in Terminal.app:  .build/release/spike-tap $*"
  echo "   and allow Terminal under System Settings > Privacy & Security > Screen & System Audio Recording."
fi
exit $STATUS
