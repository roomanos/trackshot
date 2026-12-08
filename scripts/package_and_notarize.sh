#!/bin/zsh
# Builds TrackShot for DISTRIBUTION: builds → signs (hardened runtime) →
# notarizes → staples → builds a drag-to-install DMG. The result is
# build/TrackShot.dmg, which passes Gatekeeper and opens with a double click.
#
# ── ONE-TIME SETUP ───────────────────────────────────────────────────────────
# 1) A "Developer ID Application" certificate must be in your Keychain:
#      Apple Developer account → Certificates, IDs & Profiles → +
#      → "Developer ID Application" → create/download → double-click (adds it).
#    Verify:  security find-identity -v -p codesigning | grep "Developer ID Application"
#
# 2) A notarytool credentials profile (stores the password in the Keychain, once):
#      xcrun notarytool store-credentials trackshot-notary \
#        --apple-id "YOUR_APPLE_ID@example.com" \
#        --team-id  "YOUR_TEAM_ID" \
#        --password "APP_SPECIFIC_PASSWORD"
#    App-specific password: appleid.apple.com → Sign-In & Security →
#    App-Specific Passwords → +.
#
# ── USAGE ────────────────────────────────────────────────────────────────────
#   ./scripts/package_and_notarize.sh [notary-profile-name]   # default: trackshot-notary
set -e
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"

PROFILE="${1:-trackshot-notary}"
APP="build/TrackShot.app"
DMG="build/TrackShot.dmg"
ZIP="build/TrackShot.zip"
VOLNAME="TrackShot"

# 1) Build + sign. build_app.sh picks the Developer ID certificate if present.
#    DISTRIBUTION = ALWAYS UNIVERSAL. build_app.sh defaults to "this machine's
#    architecture only"; calling it as-is on an Apple Silicon Mac would silently
#    produce an arm64-only DMG that Intel Macs can't open at all. If a single
#    architecture is really wanted, run with UNIVERSAL=0.
export UNIVERSAL="${UNIVERSAL:-1}"
./scripts/build_app.sh

# Are both architectures really in the bundle? (Never silently drop Intel.)
if [ "$UNIVERSAL" = "1" ] && ! lipo -archs "$APP/Contents/MacOS/TrackShot" | grep -q "x86_64"; then
  echo "✗ A universal build was requested but the binary has no x86_64 slice:" >&2
  lipo -archs "$APP/Contents/MacOS/TrackShot" >&2
  exit 1
fi

# 2) Really signed with Developer ID? (An Apple Development signature CANNOT be notarized.)
if ! codesign -dv --verbose=4 "$APP" 2>&1 | grep -q "Developer ID Application"; then
  echo "✗ $APP is not signed with 'Developer ID Application' (probably Apple Development)."
  echo "  Add a 'Developer ID Application' certificate to your Keychain and run again."
  echo "  Check: security find-identity -v -p codesigning"
  exit 1
fi
DEVID=$(security find-identity -v -p codesigning | grep "Developer ID Application" | head -1 | sed 's/.*"\(.*\)"/\1/')

# 3) Notarize the app (send as a zip, wait), then staple the ticket to the app.
echo "→ Notarizing the app (profile: $PROFILE)…"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"          # ditto keeps signatures/symlinks intact
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait --timeout 45m
xcrun stapler staple "$APP"                       # so the first launch works offline
rm -f "$ZIP"

# 4) Build the polished DMG from the stapled app (background + layout + signature).
#    make_dmg.sh does not rebuild the app; it packages the app stapled above
#    and signs the DMG with Developer ID + --timestamp.
./scripts/make_dmg.sh

# 5) Notarize + staple the DMG.
echo "→ Notarizing the DMG…"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait --timeout 45m
xcrun stapler staple "$DMG"

# 6) Verify.
echo "=== Verification ==="
spctl -a -vvv --type exec "$APP" 2>&1 | head -3
xcrun stapler validate "$DMG"
echo "✓ Ready to distribute: $DMG"
