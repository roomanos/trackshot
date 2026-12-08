# TrackShot — Release & Distribution

TrackShot ships via **Developer ID + Notarization** (direct download / DMG),
**not** the Mac App Store.

**Why not the App Store:** the core features — cursor tracking, click ripples,
the keystroke overlay, and the global ⌘⇧R hotkey — rely on
`NSEvent.addGlobalMonitorForEvents` (global input monitoring). Those global
monitors do not work under the **App Sandbox**, which the Mac App Store
requires. Sandboxing would gut the product, so we distribute directly, the same
way Screen Studio and CleanShot X do.

> You don't need any of this to build and run TrackShot yourself — see the
> README. This document is for producing a signed, notarized, distributable DMG.

## What's in place

| Piece | File |
|---|---|
| Hardened-runtime signing | `scripts/build_app.sh` (`--options runtime --timestamp` + entitlements) |
| Entitlements (non-sandbox, minimal) | `Support/TrackShot.entitlements` (camera + microphone only; TCC gates the rest) |
| Privacy manifest | `Support/PrivacyInfo.xcprivacy` (UserDefaults CA92.1, FileTimestamp C617.1) |
| Usage strings | `Support/Info.plist` (camera + microphone) |
| Universal build + notarize + DMG | `scripts/package_and_notarize.sh` |

## Permissions the app requests (all via TCC, at runtime)

- **Screen Recording** — ScreenCaptureKit (required to record).
- **Input Monitoring** — `IOHIDRequestAccess`, for cursor/click/keystroke data.
- **Camera / Microphone** — optional webcam PiP and voice-over.

## Local dev build

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./scripts/build_app.sh --launch
```

Signs with your **Apple Development** certificate if you have one (hardened
runtime, but not notarizable), otherwise ad-hoc. `spctl` will say `rejected` —
that's expected until the app is notarized.

## Release build (Gatekeeper-approved DMG)

One-time setup:

1. Get a **Developer ID Application** certificate (Apple Developer → Certificates)
   and add it to your Keychain.
2. Store notary credentials once:
   ```bash
   xcrun notarytool store-credentials trackshot-notary \
     --apple-id "you@example.com" --team-id "YOUR_TEAM_ID" \
     --password "APP_SPECIFIC_PASSWORD"
   ```
   (App-specific password: appleid.apple.com → Sign-In & Security.)

Then, for every release:

1. Bump `CFBundleShortVersionString` / `CFBundleVersion` in `Support/Info.plist`
   and add the version's entry to `Sources/TrackShot/Models/ReleaseNotes.swift`.
2. Run:
   ```bash
   ./scripts/package_and_notarize.sh
   # → builds a universal binary, signs, notarizes + staples the app,
   #   produces build/TrackShot.dmg, notarizes + staples that too
   ```
3. Before uploading, **mount the DMG and check what is really inside**: the
   app's version, `lipo -archs` (should list `x86_64 arm64`), and that a string
   unique to this version is present in the binary
   (`LC_ALL=C grep -a -c "<new release-note text>" TrackShot`). Notarization
   "Accepted" proves the code is signed, not that it is the code you meant to ship.

Order matters: **build → sign → notarize → staple → DMG**. Notarization tickets
are bound to the exact code signature, so never rebuild between submitting and
stapling.

The script refuses to proceed unless a Developer ID certificate is present, and
verifies `spctl` + `stapler validate` at the end.

## Publishing (maintainers)

Official builds are hosted at <https://roomanos.com/download>. After the DMG is
uploaded, the version is announced to existing installs by adding it to the
update manifest the app polls (`https://roomanos.com/api/appcast`). Upload the
DMG first, then bump the manifest — never the other way around, or existing
users are pointed at a build that doesn't exist yet.
