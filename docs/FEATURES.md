# TrackShot — Feature Overview

**TrackShot is a premium macOS screen recorder that turns raw captures into
polished, share-ready videos — automatically.** Record your screen and camera,
let the cursor-tracking zoom do the camera work, then fine-tune everything on a
magnetic timeline and export a studio-grade MP4.

A Roomanos product · macOS 14+ · Apple Silicon & Intel (universal)

---

## Recording

- **One-shortcut recording** — start/stop from anywhere with **⌘⇧R**, the menu
  bar, or the in-editor Record button. Optional 3/5/10-second countdown.
- **Cursor intelligence, captured live** — TrackShot records your cursor path,
  clicks and cursor shapes as *data*, not just pixels. That's what powers
  smooth zooms, cursor smoothing and click effects in the editor.
- **Webcam capture** — record your camera alongside the screen, perfectly
  synchronized, for picture-in-picture or full-frame "talking head" scenes.
- **System audio + microphone** — capture app/system sound; microphone capture
  on macOS 15+.
- **Keystroke capture (opt-in)** — show pressed keys and shortcuts as an
  elegant overlay in the final video.
- **Notifications stay out** — notification banners (and desktop widgets) are
  excluded from the recording by default. Toggleable.
- **Menu bar stays out** — full-screen recordings start just below the menu bar,
  so its icons, clock and the notch strip stay out of the video. On by default,
  toggleable.
- **Teleprompter** — a faint, adjustable script overlay (**⌘⇧P**) with
  auto-scroll that is *never* visible in the recording.
- **Recording HUD** — a discreet timer pill showing elapsed time and the take's
  file name; the red display border and all TrackShot windows are excluded from
  the capture.
- **Safety built in** — low-disk guard before recording, automatic clean
  finalisation if the display configuration changes mid-take.
- **Multi-display aware** — pick which display to record.

## Automatic polish

- **Cursor-tracking auto-zoom** — TrackShot suggests zoom moments from your
  clicks and follows the action with a smooth virtual camera.
- **Draw-to-zoom** — circle an area in the preview to pin a zoom exactly there.
- **Cursor cosmetics** — enlarge the cursor, smooth its path, add click
  ripples, or spotlight it. Or hide it entirely.
- **Remove idle pauses** — one click cuts the dead air (three aggressiveness
  levels), turning a 10-minute take into a tight demo.

## Editor — a magnetic timeline

- **Ripple editing** — split (**S**), trim, delete; cuts close up instantly and
  every other track stays glued to the content. Filmstrip clip blocks with
  visible seams.
- **Per-clip speed** — 0.5×–4× per clip (sped-up clips play silently, no
  chipmunk audio).
- **Zoom track** — add, move, resize and re-scale zoom segments directly on the
  timeline.
- **Scenes track** — pin *Camera only / Screen only / Camera + Screen* layouts
  with animated transitions (adjustable duration). Perfect for intros and
  outros with your face full-frame.
- **Text track** — three essential styles:
  - **Lower third** — news-style name + role card with a brand accent bar
  - **Caption** — a soft pill for short annotations
  - **Title** — big centred statement text
  Nine-position placement grid, automatic word-wrap (long text can never
  overflow or break its position), gentle fade in/out.
- **Full undo** — ⌘Z across clips, zooms, scenes and text.
- **Instant open** — recordings open with a poster frame immediately; no black
  loading stage.

## Look & branding

- **Backgrounds** — 8 curated mesh gradients, solid colors, animated motion
  backgrounds, or your own image.
- **Layout** — aspect presets (Auto, 16:9, 9:16, 1:1, 4:3), padding, corner
  radius, drop shadow, optional macOS-style window frame.
- **Style presets** — Clean / Vibrant / Focus / Social: one click restyles
  background, padding, zoom and cursor together.
- **Talking avatars** — put your own illustrated presenter in the webcam's place;
  its mouth follows the voiceover ([how to add one](AI_ASSISTANTS.md#avatars)).
- **Webcam PiP** — position, size, circular mask, shadow.
- **Background music** — add your own MP3/WAV/M4A/AIFF, with volume control
  and automatic looping. (Builds can also bundle a track library; see
  `Resources/README.md`.)

## Export

- **MP4 (H.264 or HEVC)** up to 60 fps, smart bitrate; **GIF** for quick shares.
- **Presets** — Fast 1080p · Standard 1440p · High native-HEVC · Square ·
  Vertical (social-ready 9:16).
- **Machine-friendly** — exports run at background priority: your Mac stays
  responsive while rendering, with automatic decoder recovery on flaky
  hardware sessions and precise, human-readable error messages.
- **Smart file names** — "Your name 2026-07-16 16.38.49.mp4" style suggestions.

## Library

- **All takes in one place** — Retina-sharp, uncropped previews, duration and
  resolution at a glance.
- **Favorites** — heart the keepers, filter to favorites only.
- **Quick actions** — rename, reveal in Finder, move to Trash; date-based or
  custom names.

## AI assistants

- **Demos on request** — connect Claude or another MCP client and ask for a
  video of a website. It rehearses, records with its own animated pointer, adds
  zooms and captions, and exports. The result is a normal, editable project.
  See [AI_ASSISTANTS.md](AI_ASSISTANTS.md).

## Privacy & platform

- **Everything stays on your Mac** — no accounts, no uploads, no analytics.
  Recordings live in `~/Movies/TrackShot` as plain folders you own.
- **Native through and through** — Swift + SwiftUI + ScreenCaptureKit + Metal;
  hardened runtime; universal binary (Apple Silicon + Intel); macOS 14+.
