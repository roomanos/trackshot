# TrackShot User Guide

Everything you need to go from first launch to a polished, exported video.

---

## 1. Getting started

**Install** — move `TrackShot.app` to `/Applications` and launch it. TrackShot
lives in your **menu bar** (the cursor-and-dot icon) and also opens a main
window with your recording library.

**Permissions** — on first recording, macOS asks for:
- **Screen Recording** (required) — System Settings → Privacy & Security →
  Screen Recording → enable TrackShot, then relaunch if prompted.
- **Camera** (only if you enable webcam capture)
- **Microphone** (only if you enable mic capture, macOS 15+)
- **Input Monitoring** (only if you enable keystroke capture)

**Requirements** — macOS 14 Sonoma or later, Apple Silicon or Intel.

## 2. Recording

Open the menu bar icon and choose your options:

| Option | What it does |
|---|---|
| Display picker | Choose which display to record (multi-monitor) |
| System audio | Capture app and system sound |
| Microphone | Capture your voice (macOS 15+) |
| Show keystrokes | Record pressed keys for an on-video overlay |
| Camera (webcam) | Record your camera in sync with the screen |
| Hide notifications | Keep banners/widgets out of the video (default on) |
| Countdown | Off / 3 / 5 / 10 seconds |

Press **Start Recording** (or **⌘⇧R** from anywhere — it also stops the take).
While recording you'll see a red border around the captured display and a small
timer pill showing elapsed time and the take's name — neither appears in the
video. Stopping drops you straight into the editor.

**Teleprompter** — press **⌘⇧P** anytime to show a faint script overlay that is
never captured. Hover it for controls: edit the script, drag the ⣿ handle to
move, drag the corner to resize, set opacity and text size, or hit ▶ for
hands-free auto-scroll (tortoise/hare buttons adjust speed). **⌘⇧P** hides it
again.

## 3. The editor

The editor has three areas: the **preview stage** (left), the **inspector**
(right), and the **timeline** (bottom) with up to four tracks: Clips, Zoom,
Scenes, Text.

### Keyboard shortcuts

| Key | Action |
|---|---|
| Space | Play / pause |
| S | Split the clip at the playhead |
| ⌫ (Delete) | Delete the selected clip / zoom / scene / text |
| ⌘Z | Undo |
| ← / → | Step one frame |
| Home / End | Jump to start / end |
| Esc | Clear selection; press again to return to the Library |
| ⌘E | Export |
| ⌘⇧R | Start a new recording (also from the Record button, top right) |

### Clips track (cutting)

- **Seek** by clicking anywhere on the track; **drag** empty space to scrub.
- **Split**: place the playhead, press **S** (or the Split button). Clips
  appear as separate filmstrip blocks with visible seams.
- **Delete a section**: click the block, press **⌫**. The timeline *ripples* —
  the gap closes and zooms/scenes/text stay in sync automatically.
- **Trim**: select a block, then drag its left/right edge. Dragging outward
  restores previously trimmed content.
- **Speed**: select a clip and use the **1×** menu (0.5×–4×). Sped-up clips
  play silently by design.
- **Auto ✨ menu**: *Remove short/medium/long pauses* cuts idle stretches in
  one click; *Reset trim* restores the full take.

### Zoom track

- **Add**: press **+ Add zoom** (adds at the playhead), or **draw a circle**
  over the preview to zoom exactly there. TrackShot also pre-suggests zooms
  from your clicks on first open.
- **Edit**: click a pill to select — drag its body to move, its edges to
  resize; use the inspector's *New zoom level* / per-segment controls to change
  magnification. **⌫** deletes.
- The zoom camera follows your cursor within a segment unless the segment was
  drawn (then it holds that spot).

### Scenes track (camera / screen layouts)

Shown when the take has a webcam track.

- **Pin a scene**: **Scene** menu → *Camera only*, *Camera + Screen*, or
  *Screen only*. TrackShot animates between layouts; the **transition
  duration** menu (⏱) sets how long the glide takes (Instant–1.2 s).
- Typical pattern: a *Camera only* intro, the demo as *Camera + Screen* (PiP),
  a *Camera only* outro.

### Text track (captions, lower thirds, titles)

- **Add**: **+ Text** menu → *Caption*, *Lower third* (name + role), or
  *Title*.
- **Write**: with the pill selected, type directly in the track-header fields.
- **Position**: click the grid button to open the 9-position panel (corners,
  edge centres, middle). Long text wraps automatically and can never overflow
  the video or shift its anchor; line alignment follows the chosen side.
- Texts fade in/out gently and work over camera-only scenes — ideal for a
  news-style introduction of the speaker.

### Inspector (right panel)

- **Style** — one-tap looks: Clean / Vibrant / Focus / Social (Social also
  switches to 9:16 vertical).
- **Background** — mesh gradients, solid colors, animated motion backgrounds,
  or your own image.
- **Layout** — aspect (Auto/16:9/9:16/1:1/4:3), padding, corner radius,
  shadow, optional window frame.
- **Zoom** — enable/disable, default zoom level, reset to auto suggestions.
- **Cursor** — hide, size, path smoothing, click ripples, spotlight.
- **Camera** — show/hide webcam, PiP position & size, circle mask, shadow.
- **Background Music** — *Add your own…* (MP3/WAV/M4A/AIFF), or pick a bundled
  track if your build includes some (see *Music credits* for attribution);
  volume slider; music loops under the whole video.

## 4. Exporting

Press **Export** (⌘E), pick a name and location, done. Fine-tune first if you
like:

- **Presets** — Fast 1080p/30 · Standard 1440p/60 · High native/60/HEVC ·
  Square 1:1 · Vertical 9:16.
- **Format** — MP4 (H.264/HEVC) or GIF (capped to 900 px for sensible sizes).
- Exports run at **background priority**: your Mac stays fully usable while
  rendering. Progress shows in the editor; **Cancel** works instantly.
- The suggested file name includes the recording's date and your custom name.

## 5. The library

All recordings live in the library (and on disk at `~/Movies/TrackShot`,
one folder per take — yours to back up or move).

- **Open** a card to edit it. **Hover** for quick actions.
- **♥ Favorite** the keepers; the heart button in the header filters to
  favorites only.
- **Right-click** for Open / Add to Favorites / Rename / Reveal in Finder /
  Move to Trash (recordings go to the macOS Trash — recoverable).

## 6. Tips & troubleshooting

- **"Screen recording permission" errors** — System Settings → Privacy &
  Security → Screen Recording: toggle TrackShot off and on, then relaunch the
  app. Always launch TrackShot from Applications (not from a terminal).
- **Recording stopped by itself** — changing display resolution/arrangement
  mid-take finalizes the recording safely; the take up to that point is saved.
- **Preview says "Updating preview…"** — the composition is rebuilding after
  an edit; it settles in a moment.
- **A recording won't open / export fails** — the error message names the
  stage and timestamp (e.g. "while reading the screen video near 1:42").
  Recordings survive app reinstalls; edits are stored as a small `edit.json`
  sidecar next to the movie files.
- **Settings** — menu bar icon → Settings (⌘, — on Turkish keyboards ⌘Ö):
  appearance, launch at login, countdown, default capture options, and the
  About tab with the version history.
