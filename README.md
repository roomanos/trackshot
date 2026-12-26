<p align="center">
  <img src="Icon/trackshot-1024.png" width="128" alt="TrackShot icon">
</p>

<h1 align="center">TrackShot</h1>

<p align="center">
  <b>Free, open-source screen recording for macOS.</b><br>
  Record your screen, camera and cursor — TrackShot turns it into a polished, share-ready video.
</p>

<p align="center">
  <a href="LICENSE">MIT License</a> ·
  macOS 14+ · Apple Silicon &amp; Intel ·
  100% native Swift / SwiftUI
</p>

---

TrackShot records your screen *without* the cursor and logs every mouse move and
click as data on the side. Afterwards it uses that data to add smooth zooms that
follow the action, a re-drawn cursor and click effects — then you refine
everything on a timeline and export an MP4 or GIF. No editor round-trip, no
account, no upload, no subscription, no watermark.

## Features

- **Recording** — full screen, a window or a dragged-out area; system audio,
  microphone, webcam, optional keystroke overlay, countdown, a teleprompter
  that never shows up in the recording, and a global **⌘⇧R** shortcut.
- **Auto-zoom** — clicks become zoom moments; a spring-driven virtual camera
  glides in, follows the cursor and eases back out. Draw on the preview to pin
  a zoom exactly where you want it.
- **Cursor, re-drawn** — bigger, smoother, with click ripples or a spotlight
  (or hidden).
- **Magnetic timeline** — split, trim, ripple-delete, per-clip speed (0.5×–4×),
  *Remove Silence*, a scenes track (camera / screen / both, with animated
  transitions), text with animated entrances, blur regions, voice-over
  re-recording, full undo/redo.
- **Looks** — mesh-gradient, solid, animated or custom-image backgrounds,
  padding, rounded corners, shadows, window frames, aspect presets
  (16:9, 9:16, 1:1, 4:3), shaped webcam bubble with a gradient rim.
- **Import** any video and give it the same treatment.
- **Export** — MP4 (H.264 / HEVC) up to 60 fps, or GIF, with one-tap presets.
- **AI assistants (MCP)** — let Claude or another assistant film a website for
  you: it browses with its own pointer, records, edits and exports. Off by
  default; see [docs/AI_ASSISTANTS.md](docs/AI_ASSISTANTS.md).
- **Private by design** — everything stays on your Mac. No accounts, no
  analytics. On its own, TrackShot's only network request is a version check
  against `roomanos.com`; an assistant you connect can open web pages too.

See [docs/FEATURES.md](docs/FEATURES.md) for the long version and
[docs/USER_GUIDE.md](docs/USER_GUIDE.md) for a walkthrough.

## Download

Grab the latest signed and notarized build from
**[roomanos.com/download](https://roomanos.com/download)**, open the `.dmg` and
drag TrackShot to Applications.

## Build from source

You need macOS 14+ and **Xcode** (the full app, not just the Command Line
Tools — Swift 5.9+).

```bash
git clone https://github.com/roomanos/trackshot.git
cd trackshot

# Build, bundle and sign a local app → build/TrackShot.app, then launch it
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./scripts/build_app.sh --launch

# Run the test suite (renders synthetic recordings end to end — no permissions needed)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

`build_app.sh` signs with the first code-signing identity it finds (Developer ID,
then Apple Development) and falls back to an ad-hoc signature, so it works
without an Apple Developer account. An ad-hoc build is fine for development, but
macOS tracks permissions per signature: keep signing with the same identity so
you don't have to re-grant Screen Recording after every build.

> **Launch the app with `open build/TrackShot.app`, not by running the binary
> from a terminal.** macOS ties Screen Recording permission to the "responsible
> process", so a terminal-launched copy is refused even when TrackShot is
> allowed in System Settings.

On first recording macOS asks for **Screen Recording**; **Input Monitoring**
(cursor and key data), **Camera** and **Microphone** are asked for when you turn
those features on.

Release builds (Developer ID signing, notarization, DMG) are described in
[RELEASE.md](RELEASE.md).

## How it works

1. **Capture** — ScreenCaptureKit records the screen with the cursor hidden to
   `capture.mov`, while mouse positions (120 Hz), clicks and key presses go to
   `events.json`. Both share the host clock, so they line up exactly.
   Recordings live in `~/Movies/TrackShot/`.
2. **Camera** — `CameraTimeline` turns clicks into zoom/pan keyframes on a
   fixed 60 Hz grid.
3. **Compositing** — `FrameComposer` (Core Image / Metal) applies the camera,
   background, rounded corners, shadow, synthetic cursor, ripples and text to
   every frame. The *same* composer drives the live preview and the export, so
   what you see is what you get.

More detail, and a map of the code, in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Contributing

Bug reports, ideas and pull requests are very welcome — see
[CONTRIBUTING.md](CONTRIBUTING.md) for how to set up, what to expect from a
review, and some good first areas.

## License

TrackShot is released under the [MIT License](LICENSE). Copyright © 2026
Tunru Ozman.

The **TrackShot** name and app icon identify the official builds from
[Roomanos](https://roomanos.com). The license covers the code; if you
distribute a modified build, please give it a different name and icon so people
can tell it apart from the original.

Background-music files are deliberately **not** part of this repository (their
licenses allow use inside videos, not redistribution in a repo). TrackShot
works without them; see [Resources/README.md](Resources/README.md) to bundle
your own.
