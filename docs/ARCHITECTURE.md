# TrackShot architecture

A tour of how TrackShot is put together, for people who want to read or change
the code. About 20 000 lines of Swift, no third-party dependencies — just Apple
frameworks (SwiftUI, AppKit, ScreenCaptureKit, AVFoundation, Core Image, Metal,
Vision).

## The big idea

TrackShot records **pixels and intent separately**.

- The screen is captured *without* the cursor (`capture.mov`).
- The cursor path (120 Hz), clicks, cursor shapes and — if enabled — key presses
  are logged as data (`events.json`), on the same host clock as the video.
- Everything the viewer sees in the final video — zoom, the cursor, click
  ripples, backgrounds, text, the webcam bubble — is **drawn afterwards** from
  that data. So all of it stays editable, and a recording is never "baked".

The same compositor draws the live preview and the final export, so what you see
in the editor is exactly what you get.

## A recording on disk

Each take is a plain folder in `~/Movies/TrackShot/` (`RecordingSession`,
[Models/Session.swift](../Sources/TrackShot/Models/Session.swift)):

| File | What it is |
|---|---|
| `capture.mov` | the screen (or an imported video) |
| `events.json` | mouse samples, clicks, cursor shapes, key presses, metadata |
| `camera.mov` | optional webcam recording |
| `edit.json` | the user's edit: kept ranges, zooms, scenes, text, blur, styling |
| `name.txt`, `favorite` | custom name and favorite marker |
| `waveform.json` | cached loudness envelope (derived, safe to delete) |

Nothing is stored in a database; you can copy, back up or delete a take in Finder.

## Source layout

```
Sources/TrackShot/
  App.swift          app entry, menu bar, windows, AppState (the shared coordinator)
  Capture/           getting data in
  Render/            turning data into frames
  Automation/        MCP server: an AI assistant films web pages
  Models/            session files, diagnostics, update check, release notes
  UI/                SwiftUI + AppKit views
```

### Capture/

| File | Role |
|---|---|
| `CaptureEngine.swift` | ScreenCaptureKit stream → `capture.mov` (+ system audio, mic). Excludes TrackShot's own windows from the capture. |
| `CaptureTarget.swift` | what to record: a display, a window, or a dragged-out area |
| `MouseTracker.swift` | 120 Hz mouse position, clicks, key presses (global `NSEvent` monitors) |
| `CameraRecorder.swift` | webcam → `camera.mov`, same clock |
| `VoiceoverRecorder.swift` | narration → `.m4a`, reports its host-clock start so it lines up |
| `HotKey.swift` | the global ⌘⇧R hotkey (Carbon; needs no Accessibility permission) |

The global event monitors are why TrackShot ships outside the Mac App Store: they
don't work inside the App Sandbox.

### Render/

| File | Role |
|---|---|
| `CameraTimeline.swift` | the edit model (`EditDocument`, zoom/scene/text/blur segments) and the spring-driven virtual camera that turns clicks into smooth zoom/pan |
| `ClipMap.swift` | kept ranges ↔ source time; builds the `AVMutableComposition` for cuts and per-clip speed |
| `FrameComposer.swift` | the heart: one frame in, one finished frame out — camera transform, background, rounded corners, shadow, cursor, ripples, text, blur, webcam bubble (Core Image) |
| `PiPVideoCompositor.swift` | custom `AVVideoCompositing` that feeds screen + webcam frames to the composer for the live preview |
| `ExportRenderer.swift` | reads the composition, runs the composer on a fixed time grid, writes MP4 (H.264/HEVC) |
| `GifRenderer.swift` | same pipeline → animated GIF |
| `Backgrounds.swift`, `CameraShape.swift`, `TextAnimation.swift` | the look: gradients/animated backdrops, webcam bubble shapes, text entrances |
| `SourceOrientation.swift` | applies `preferredTransform` so portrait phone clips stand upright |
| `PersonSegmenter.swift` | on-device person segmentation (Vision) for the webcam bubble |
| `Avatar.swift`, `MouthTrack.swift` | talking avatar: picture packs and their poses, lip sync worked out from the sound |
| `IdleTrimmer.swift`, `AudioWaveform.swift`, `Voiceover.swift`, `ClickSound.swift` | silence/idle detection, waveform, voice-over takes, click sound |

Export is deliberately gentle on the machine: it runs at low priority with a
low-priority Core Image context and zero-copy 420f reads, because saturating the
GPU can make macOS kill the WindowServer. Keep that in mind when you touch the
export path.

### UI/

- `LibraryView` — the grid of recordings; `EditorView` — the editor (preview,
  inspector panels, timeline) with its `EditorModel`.
- `*TimelineView` files — one per timeline track (clips, zoom, scenes, text,
  blur, audio, voice-over).
- `RecorderMenuView`, `RecordingAreaPicker`, `RecordingHUD`, `CountdownOverlay`
  — the record flow. `Teleprompter`, `FullscreenPlayer`, `WelcomeView`,
  `SettingsView`, `BugReporter` — the rest.

### Automation/

`TrackShot --mcp` (what an assistant launches) is only a bridge: it speaks MCP
over stdio and forwards tool calls to the running app over a Unix socket. The app
must do the recording itself, because macOS credits a child process's screen
access to whoever launched it.

| File | Role |
|---|---|
| `MCPBridge.swift` | JSON-RPC over stdio, the tool list and its schemas |
| `AutomationServer.swift` | the app's end of the socket; off unless enabled in Settings |
| `AutomationController.swift` | the tools, on top of `CaptureEngine` and a headless `EditorModel` |
| `WebStage.swift` | the browser window and the "hand" that moves, clicks, types and scrolls |
| `DemoScript.swift` | shot-list model, pointer path, steps → zooms, captions and cuts |

The presenter's pointer goes into `events.json` through `MouseTracker`'s virtual
mode, so auto-zoom, smoothing and ripples work as for a person's take.

### Models/

`UpdateChecker` is the only code that touches the network (it fetches the
latest version number from `roomanos.com/api/appcast`). `Diagnostics` keeps a
small in-memory log used by *Report a Bug*; nothing leaves the machine unless
the user sends the email themselves. `ProjectLinks` holds the project's URLs.

## Tests

`Tests/TrackShotTests/` renders synthetic recordings through the real pipeline
(no screen permission needed) and asserts on frames, timing and edit logic. Run
with `swift test`. `AVKitLinkTests` guards a linker setting that, if lost, makes
the app abort without a crash report — see the comment in `Package.swift`.

## Build and release

`scripts/build_app.sh` builds with SwiftPM, wraps the binary into a `.app`
(Info.plist, icon, privacy manifest) and signs it with the hardened runtime.
`scripts/package_and_notarize.sh` adds universal binaries, Apple notarization
and the DMG. See [RELEASE.md](../RELEASE.md).
