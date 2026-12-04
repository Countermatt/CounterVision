#!/bin/zsh
# Builds ~/Applications/COUNTERVISION.app (release; the app is named COUNTERVISION, the SwiftPM product / executable stay "Visualiser"): executable + App/Info.plist + the VisEngine shader bundle,
# ad-hoc signed with App/Visualiser.entitlements (hardened runtime OFF for now; notarisation is H8).
# Does NOT launch the app.
#
# The app is written OUTSIDE the project: ~/Documents is iCloud-synced here, and the sync adds extended
# attributes after signing, which invalidates the signature (and the audio-capture permission tied to it).
#
# Usage: Scripts/make-app.sh [--scratch-path .build-app] [--debug] [--out DIR]   (default DIR: ~/Applications)
set -euo pipefail
cd "$(dirname "$0")/.."

SCRATCH=.build-app
CONFIG=release
OUT="$HOME/Applications"
while (( $# )); do
  case "$1" in
    --scratch-path) SCRATCH="$2"; shift 2 ;;
    --debug) CONFIG=debug; shift ;;
    --out) OUT="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

swift build -c "$CONFIG" --scratch-path "$SCRATCH" --product Visualiser
BIN=$(swift build -c "$CONFIG" --scratch-path "$SCRATCH" --show-bin-path)

mkdir -p "$OUT"
APP="$OUT/COUNTERVISION.app"
RES_BUNDLE="$BIN/Visualiser_VisEngine.bundle"
[[ -x "$BIN/Visualiser" ]] || { echo "missing executable $BIN/Visualiser" >&2; exit 1; }
[[ -d "$RES_BUNDLE" ]] || { echo "missing resource bundle $RES_BUNDLE" >&2; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Visualiser" "$APP/Contents/MacOS/Visualiser"
cp App/Info.plist "$APP/Contents/Info.plist"
# App icon (rebuild with `swift Scripts/make-icon.swift` after a logo change).
cp App/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# ShaderLibrary looks for Bundle.main.resourceURL/Visualiser_VisEngine.bundle → its resourceURL/Shaders.
ditto --norsrc --noextattr --noacl "$RES_BUNDLE" "$APP/Contents/Resources/Visualiser_VisEngine.bundle"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
# codesign rejects extended attributes ("resource fork, Finder information, or similar detritus").
xattr -cr "$APP"

# Sign inside-out: the nested resource bundle first, then the app (no --deep).
codesign --force --sign - "$APP/Contents/Resources/Visualiser_VisEngine.bundle"
codesign --force --sign - --entitlements App/Visualiser.entitlements "$APP"
codesign --verify --strict "$APP"

SHADERS="$APP/Contents/Resources/Visualiser_VisEngine.bundle/Contents/Resources/Shaders"
[[ -f "$SHADERS/VisCommon.metal" ]] || { echo "VisCommon.metal not where ShaderLibrary looks: $SHADERS" >&2; exit 1; }
LOGO="$APP/Contents/Resources/Visualiser_VisEngine.bundle/Contents/Resources/Images/idle-logo.png"
[[ -f "$LOGO" ]] || echo "warning: Idle logo missing ($LOGO); the Idle scene will run without it" >&2
echo "Built $APP ($CONFIG). Shaders: $(ls "$SHADERS" | wc -l | tr -d ' ') files."
echo "Run: open \"$APP\"   (first run: allow System Audio Recording in System Settings, then relaunch)"
