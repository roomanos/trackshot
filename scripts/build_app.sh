#!/bin/zsh
# Builds TrackShot, assembles the .app bundle and signs it.
# Usage: ./scripts/build_app.sh [--launch]
#
# Environment:
#   UNIVERSAL=1   build Intel + Apple Silicon in one bundle (for distribution)
#   NO_INSTALL=1  don't refresh /Applications/TrackShot.app after building
set -e
cd "$(dirname "$0")/.."

export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"

# Default: this machine's architecture only (faster).
if [ "${UNIVERSAL:-0}" = "1" ]; then
  echo "→ Building (release, universal: arm64 + x86_64)…"
  ARCH_ARGS=(--arch arm64 --arch x86_64)
else
  echo "→ Building (release)…"
  ARCH_ARGS=()
fi
swift build -c release "${ARCH_ARGS[@]}"

# Ask SwiftPM where the product is instead of guessing: with Xcode 27 the
# universal output moved from .build/apple/Products/Release to
# .build/out/Products/Release, and this script silently packaged the stale
# binary left at the old path — a DMG labelled 0.9.1 contained 0.9.0 code
# (notarization does not catch that).
BIN="$(swift build -c release "${ARCH_ARGS[@]}" --show-bin-path)/TrackShot"

# Stale-binary guard: refuse to package if any source is newer than the binary.
if [ ! -f "$BIN" ] || [ -n "$(find Sources Package.swift -type f -newer "$BIN" | head -1)" ]; then
  echo "✗ $BIN is missing or older than the sources — a stale binary would have been packaged." >&2
  exit 1
fi

# SwiftUI's VideoPlayer needs AVKit.framework linked explicitly (the overlay
# alone is not enough): without it the app aborts the instant the preview sheet
# opens — and writes no crash report. Fail loudly here instead of shipping that.
if ! otool -L "$BIN" | grep -q "Frameworks/AVKit.framework"; then
  echo "✗ AVKit.framework is not linked — the linkerSettings in Package.swift are missing." >&2
  echo "  (The app aborts with SIGABRT the moment a VideoPlayer appears, without a crash report.)" >&2
  exit 1
fi

APP="build/TrackShot.app"

echo "→ Packaging: $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/TrackShot"
cp Support/Info.plist "$APP/Contents/Info.plist"

# Privacy manifest (required-reason API declarations).
if [ -f Support/PrivacyInfo.xcprivacy ]; then
  cp Support/PrivacyInfo.xcprivacy "$APP/Contents/Resources/PrivacyInfo.xcprivacy"
fi

# Optional bundled background-music library (+ credits). Not part of the
# repository — see Resources/README.md.
if [ -d Resources/Music ]; then
  mkdir -p "$APP/Contents/Resources/Music"
  cp Resources/Music/*.mp3 "$APP/Contents/Resources/Music/" 2>/dev/null || true
  cp Resources/Music/CREDITS.txt "$APP/Contents/Resources/Music/" 2>/dev/null || true
fi

# App icon: the cursor+record brand mark, sourced from Icon/ (SVG + iconset).
# Rebuild the .icns from there if it is ever missing.
if [ ! -f Resources/AppIcon.icns ]; then
  if [ -d Icon/AppIcon.iconset ]; then
    echo "→ Generating icon (Icon/AppIcon.iconset)…"
    iconutil -c icns Icon/AppIcon.iconset -o Resources/AppIcon.icns
  elif [ -f Icon/AppIcon.icns ]; then
    cp Icon/AppIcon.icns Resources/AppIcon.icns
  fi
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Sign with the Hardened Runtime (required for notarization). Prefer a
# "Developer ID Application" cert (release/notarizable); fall back to
# "Apple Development" for local runs, then ad-hoc.
ENT="Support/TrackShot.entitlements"
if [ -f "$ENT" ]; then
  ENT_ARGS=(--entitlements "$ENT")
else
  ENT_ARGS=()
fi

IDENTITY=$(security find-identity -v -p codesigning | grep "Developer ID Application" | head -1 | sed 's/.*"\(.*\)"/\1/')
[ -z "$IDENTITY" ] && IDENTITY=$(security find-identity -v -p codesigning | grep "Apple Development" | head -1 | sed 's/.*"\(.*\)"/\1/')

if [ -n "$IDENTITY" ]; then
  echo "→ Signing (hardened runtime): $IDENTITY"
  codesign --force --options runtime --timestamp "${ENT_ARGS[@]}" --sign "$IDENTITY" "$APP"
else
  echo "→ No signing identity found — ad-hoc signature (hardened runtime, no timestamp; cannot be notarized)"
  codesign --force --options runtime "${ENT_ARGS[@]}" --sign - "$APP"
fi

# If TrackShot is installed in /Applications, refresh that copy too so the app
# launched from the Dock is never stale. Set NO_INSTALL=1 to skip this.
if [ "${NO_INSTALL:-0}" != "1" ] && [ -d "/Applications/TrackShot.app" ]; then
  ditto "$APP" "/Applications/TrackShot.app"
  echo "✓ Updated /Applications/TrackShot.app"
fi

echo "✓ Ready: $APP"
if [ "$1" = "--launch" ]; then
  open "$APP"
fi
