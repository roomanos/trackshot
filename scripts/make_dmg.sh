#!/bin/zsh
# Builds a polished drag-to-install DMG (background image + layout + volume icon)
# from build/TrackShot.app (made and signed by build_app.sh).
#
#   ./scripts/make_dmg.sh            # build the DMG + sign it with Developer ID (if present)
#
# Note: this script does NOT notarize. For distribution use
# scripts/package_and_notarize.sh (which calls this one). The Finder layout needs
# automation permission; without it you get a clean DMG with no background.
set -e
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

APP="build/TrackShot.app"
DMG="build/TrackShot.dmg"
VOL="TrackShot"
[ -d "$APP" ] || { echo "✗ $APP not found — run ./scripts/build_app.sh first"; exit 1; }

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist" 2>/dev/null || echo "")
echo "→ Preparing DMG (TrackShot ${VERSION})…"

# 1) Generate the background image (HiDPI tiff).
TMP=$(mktemp -d)
swift scripts/make_dmg_bg.swift "$TMP" >/dev/null
xcrun tiffutil -cathidpicheck "$TMP/dmg-bg.png" "$TMP/dmg-bg@2x.png" -out "$TMP/dmg-bg.tiff" 2>/dev/null \
  || cp "$TMP/dmg-bg@2x.png" "$TMP/dmg-bg.tiff"

# 2) Clean up any previously mounted volume and DMG.
hdiutil detach "/Volumes/$VOL" >/dev/null 2>&1 || true
rm -f "$DMG"

# 3) Create an empty, writable DMG; put the app + an Applications shortcut + the
#    background in it. The source is an EMPTY folder (passing /dev/null leaks a
#    "null" device file into the volume).
SIZE_MB=$(( $(du -sm "$APP" | cut -f1) + 60 ))
RW="$TMP/rw.dmg"
STAGE="$TMP/stage"; mkdir -p "$STAGE"
hdiutil create -srcfolder "$STAGE" -volname "$VOL" -fs HFS+ \
  -fsargs "-c c=64,a=16,e=16" -format UDRW -size "${SIZE_MB}m" "$RW" >/dev/null
MOUNT=$(hdiutil attach -readwrite -noverify -noautoopen "$RW" | grep "/Volumes/$VOL" | sed 's/.*\(\/Volumes.*\)/\1/')
[ -d "$MOUNT" ] || MOUNT="/Volumes/$VOL"

cp -R "$APP" "$MOUNT/"
ln -s /Applications "$MOUNT/Applications"
mkdir "$MOUNT/.background"
cp "$TMP/dmg-bg.tiff" "$MOUNT/.background/dmg-bg.tiff"

# 4) Finder layout (background, icon size, positions). Skipped without permission.
if osascript <<EOF 2>/dev/null
tell application "Finder"
  tell disk "$VOL"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {300, 140, 940, 580}
    set opts to the icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 120
    set text size of opts to 12
    set background picture of opts to file ".background:dmg-bg.tiff"
    set position of item "TrackShot.app" of container window to {165, 205}
    set position of item "Applications" of container window to {475, 205}
    update without registering applications
    delay 1
    close
  end tell
end tell
EOF
then
  echo "✓ DMG layout (background + icons) applied"
else
  echo "⚠︎ No Finder automation permission — producing a clean DMG without a background (run from your own Terminal to get the background too)"
fi

# Volume icon (the app icon) — write it AFTER the Finder layout, otherwise
# Finder's window refresh can drop the file.
if [ -f Resources/AppIcon.icns ]; then
  cp Resources/AppIcon.icns "$MOUNT/.VolumeIcon.icns"
  xcrun SetFile -a C "$MOUNT" 2>/dev/null || true
fi
sync

# 5) Unmount, then convert to a compressed read-only DMG.
hdiutil detach "$MOUNT" >/dev/null 2>&1 || hdiutil detach "/Volumes/$VOL" >/dev/null 2>&1 || true
hdiutil convert "$RW" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null
rm -rf "$TMP"

# 6) Sign the DMG if a Developer ID is available (required for notarization; --timestamp is mandatory).
DEVID=$(security find-identity -v -p codesigning | grep "Developer ID Application" | head -1 | sed 's/.*"\(.*\)"/\1/')
if [ -n "$DEVID" ]; then
  codesign --force --timestamp --sign "$DEVID" "$DMG"
  echo "✓ DMG signed: $DEVID"
fi

SIZE=$(du -h "$DMG" | cut -f1)
echo "✓ Ready: $DMG ($SIZE)"
echo "  For Gatekeeper approval (distribution): ./scripts/package_and_notarize.sh"
