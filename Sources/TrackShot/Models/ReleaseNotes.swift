import Foundation

/// One released version, shown in Settings → About → What's New.
struct ReleaseNote: Identifiable {
    let version: String
    let date: String
    let highlights: [String]
    var id: String { version }
}

/// The app's release history, newest first. Add an entry here (and bump the
/// version in Support/Info.plist) for every release.
enum ReleaseNotes {
    static let all: [ReleaseNote] = [
        ReleaseNote(version: "0.11.0", date: "26 December 2026", highlights: [
            "Let an AI assistant film your website: connect Claude or another MCP client and ask for a demo. It opens the page, rehearses, records with its own animated pointer, then adds zooms and captions and exports. The result is a normal project you can edit. Off by default — turn it on in Settings → AI Assistants.",
            "Talking avatars: put an illustrated presenter in the webcam's place. Its mouth follows your voiceover in any language, worked out on your Mac. TrackShot comes without avatars; the guide on GitHub shows how to add your own, then pick it under Camera → Presenter.",
            "Assistants can add narration too: they bring in the audio from a voice service you connect, even out its level and time the video to it.",
            "Your mouse stays yours while an assistant records: the pointer in the video is virtual, and a red frame with a Stop button shows that a take is running.",
        ]),
        ReleaseNote(version: "0.10.0", date: "8 December 2026", highlights: [
            "TrackShot is now completely free and open source. No trial, no license key, no watermark, no limits — record, edit and export as much as you like.",
            "The source code is on GitHub under the MIT license: read it, fork it, and send improvements. Settings → About has the link.",
            "If you bought a license: thank you — you helped build this. You don't need to do anything; your key is no longer required.",
            "Gone with the paywall: the trial countdown, the Unlock screen and the License tab. TrackShot no longer talks to a license server — its only network use is checking for a newer version.",
        ]),
        ReleaseNote(version: "0.9.4", date: "8 November 2026", highlights: [
            "Fixed: a video you shot upright on your iPhone used to open sideways — turned 90° and squeezed into a landscape box. Portrait clips now open the right way up, in the editor, in the full-screen preview and in the MP4 and GIF you export.",
            "Clips you already imported are fixed too — open them again and they stand upright. Nothing to re-import.",
        ]),
        ReleaseNote(version: "0.9.3", date: "28 October 2026", highlights: [
            "A webcam bubble with character: pick Circle, Squircle, Organic, Pebble or Rounded in the Camera panel. Organic gives your camera a hand-cut, slightly wonky outline that feels made rather than generated.",
            "A colored rim around the bubble — Aurora, Sunset, Ocean, Mint, Ember, Candy or White gradients, with a width you choose. New projects start with Organic and Aurora; your existing projects keep exactly the look they had.",
            "Scene changes that grow: switch to Camera only and the bubble swells out of its corner into the full window while the screen sinks back behind it, then shrinks back into its corner on the way out. Showing or hiding the camera now pops it in and out instead of a plain fade.",
            "Text entrances: give each caption, lower third or title its own way in — Fade, Rise, Pan, Pop, Wipe, Blur, Breathe, Baseline, Drift, Tumble or Typewriter. Hover a tile in the ✨ picker to watch it play before you choose. Texts leave with a short fade.",
            "Fading text keeps its true color all the way through, instead of darkening as it comes and goes.",
            "Fixed: in the library, the ⌘⇧R shortcut hint could sit on top of the New Recording and Open Video buttons and run past the window's edge. It now has its own line under the buttons.",
        ]),
        ReleaseNote(version: "0.9.2", date: "19 October 2026", highlights: [
            "Your video keeps its size: the timeline now scrolls under the preview instead of squeezing it. Add as many zooms, captions and blurs as you like — the picture stays put. Drag the divider between them to make the video bigger or smaller (double-click to reset); TrackShot remembers your choice.",
            "Full-screen preview: watch your edit full screen with the new button next to the scrubber, or press F. Space plays and pauses, ← → step a frame, Esc takes you back to the editor.",
            "Re-record part of your narration: on the new Voiceover track, mute the stretch you don't like, then press Record Here — the video plays while you speak, and the new take replaces the old audio exactly there. Space finishes, Esc cancels.",
            "Record from the playhead with Record Voiceover, or bring in narration recorded elsewhere with Import Audio File. Each take has its own volume, and you choose whether the original sound under it is muted, lowered or kept.",
            "Takes behave like the recording's own audio: they follow your cuts, play in the preview and the export, and one ⌘Z undoes them. Remove Silence now listens to your new takes too, so it never cuts words out of them.",
            "Fixed: on a timeline cut into many clips — after Remove Silence, say — the cursor, clicks and zooms could drift a little out of step with the picture. They now stay frame-accurate however many cuts you make.",
            "Fixed: with a blur selected, Delete didn't remove it and Esc left the editor instead of deselecting it.",
        ]),
        ReleaseNote(version: "0.9.1", date: "15 September 2026", highlights: [
            "Calmer zoom: zooming in now eases in gently instead of lurching, and the camera glides straight to what you're pointing at. Zooms that sit close together flow into one another instead of pulling out and diving back in — your existing projects get the new motion automatically.",
            "Fixed: a zoom that started inside a part you cut out used to snap in on a single frame right after the cut. The camera now simply picks up after the cut and eases in.",
            "Full-screen recordings now leave out the menu bar: the video starts just below it, so its icons, clock and the notch strip stay out. On by default — switch it off with “Hide menu bar” in the record menu or in Settings, for example to keep the top edge of an app you record in full screen on an external display.",
            "Fixed: the recording timer and Stop button could end up in the video itself — whenever no TrackShot window was on screen as the take started. TrackShot's own controls now always stay out of your recordings.",
            "During an area recording the timer now sits outside the area whenever the screen has room — even an area that fills the screen leaves it a spot over the Dock instead of on top of your take.",
        ]),
        ReleaseNote(version: "0.9.0", date: "27 August 2026", highlights: [
            "Audio waveform: one combined row under your clips shows where the sound is and how much of it there is — now you can see a pause before you hear it.",
            "Remove Silence: cut the dead air out of a take in one pass. Say how quiet counts as quiet and how long a gap has to be, and the waveform marks every cut in red before you commit to any of it.",
            "It tunes itself to the recording: the starting threshold comes from that take's own room tone, so the first plan you see is usually the one you want.",
            "Removing silence refines the edit you already have — your trims and clip speeds survive it, and one ⌘Z puts the silence back.",
            "Fixed: a second blur, caption or zoom added over the same moment used to hide underneath the first and could never be selected. Overlapping items now stack into their own rows on the timeline — add as many as you like, every one of them stays clickable.",
        ]),
        ReleaseNote(version: "0.8.0", date: "25 August 2026", highlights: [
            "Choose what to record: pressing record now opens a picker — a whole screen, a single window, or an area you drag out.",
            "Window recording: click a window and only that window is in the video. Anything in front of it stays out, and the take follows the window if you move it.",
            "Area recording: drag out the part of the screen you need, then pull its edges to fit. The exact pixel size is shown while you drag, and your last area is waiting for you next time.",
            "The picker carries the switches you reach for most — system audio, microphone, camera and the countdown — so the last thing you change is right where you start the take.",
            "The red recording border, the countdown and cursor tracking now follow the region you picked instead of the whole screen. ⌘⇧R backs out of the picker or the countdown from anywhere.",
            "Window recordings are now captured at your display's full Retina resolution.",
            "Fixed: a recording that couldn't start — or couldn't be saved — used to end in silence. TrackShot now tells you what happened, and offers to open the right settings pane when it's a permission.",
        ]),
        ReleaseNote(version: "0.7.0", date: "16 August 2026", highlights: [
            "Blur: cover a password, an email address or a customer's name. Add one from the Blur track, then drag it over what you want to hide and pull its corners to fit.",
            "Three ways to hide: Frosted for a soft premium look, Mosaic when you want it obvious nothing is readable, or Solid — with ten one-click colors, so a cover can match the app you're recording.",
            "Each blur has its own stretch on the timeline, so you can hide something only while it's on screen — and it sticks to the content it covers, even through zooms and cuts.",
            "The hidden pixels never reach the exported file: the redaction happens on the raw frame, before anything else is drawn.",
            "Fixed: the settings panel no longer runs off the edge of the window — sliders, their values and the Export button stay fully visible at any window size.",
        ]),
        ReleaseNote(version: "0.6.1", date: "15 August 2026", highlights: [
            "Fixed: in the library, a recording with an unusual shape — an ultrawide monitor or a portrait clip — reached invisibly past its own card and swallowed its neighbours' mouse. Play and Edit wouldn't appear on the card you pointed at, and Rename could quietly land on the wrong recording.",
        ]),
        ReleaseNote(version: "0.6.0", date: "11 August 2026", highlights: [
            "Cursor highlight: a soft yellow halo rides with your cursor and pops orange on every click — viewers never lose track of the pointer. One switch in the Cursor panel.",
            "Click sounds: an optional crisp tick lands exactly on every click, in the preview and in the export — clicks you trim away stay silent, exactly as they should.",
            "Both new options are saved with each project, like every other cursor setting.",
            "Fixed: exporting a recording where every clip was sped up could fail with “Could not read the recording's audio.”",
            "Fixed: changing settings rapidly could leave the preview rendering a stale look until the next edit.",
        ]),
        ReleaseNote(version: "0.5.0", date: "28 July 2026", highlights: [
            "Webcam backgrounds: blur the room away or sit in front of a premium gradient scene — on-device person segmentation, nothing ever leaves your Mac.",
            "Open videos straight from Finder: right-click any video → Open With → TrackShot (or drop it on the Dock icon) and it lands in your library ready to edit.",
            "Caption styling: every caption, lower third and title now has a size slider plus text and background color controls — right next to the position picker.",
            "Drag text right on the video: click any caption on the preview to select it, drag it anywhere. The grid picker still snaps it back.",
            "Background “None”: keep your video clean — no gradient required. Styling now also saves with the project and no longer resets between recordings.",
            "Redo (⌘⇧Z) joins Undo — and ⌘Z now covers styling too: style presets, colors, sliders and text moves all step back cleanly.",
            "Right-click anything on the timeline: split, change speed, set zoom level, switch text style or delete — straight from the context menu.",
            "Fixed: the camera permission prompt could never appear on a fresh install (the camera and mic toggles silently did nothing). TrackShot now asks properly at record time.",
        ]),
        ReleaseNote(version: "0.4.0", date: "25 July 2026", highlights: [
            "Open an existing video: bring any screen recording or clip into TrackShot — from the library’s “Open Video…” button — to add cinematic backgrounds, zoom, captions and export, without re-recording it.",
            "Imported clips get the full framing editor (trim, speed, backgrounds, manual zoom, captions, music, MP4/GIF export); capture-only effects (auto-zoom, synthetic cursor, click ripples) are hidden since an imported video already has its own cursor.",
            "Zoom focus picker: drag on the frame to choose exactly where each zoom zooms in — essential for imported clips (no cursor to follow), and handy to pin any zoom to a fixed spot.",
        ]),
        ReleaseNote(version: "0.3.0", date: "18 July 2026", highlights: [
            "14-day free trial, then a one-time license unlocks recording — use it on up to 2 of your Macs.",
            "Report a Bug: send diagnostics from the Help menu; TrackShot also offers to send a report if it crashed.",
            "Signed installer (.dmg) with drag-to-Applications.",
        ]),
        ReleaseNote(version: "0.2.0", date: "17 July 2026", highlights: [
            "On-video text: captions, news-style lower thirds and big titles, with a 9-position placement grid and overflow-safe wrapping.",
            "Ripple timeline: deleting a clip closes the gap — clips, zoom, scenes and text always stay in sync.",
            "Scenes: pin Camera / Screen / Both layouts on the timeline with smooth animated transitions.",
            "Rock-solid exports: runs at background priority so your Mac stays responsive, with automatic decoder recovery and clearer errors.",
            "Library: favorites with filtering, Retina-sharp uncropped previews, resolution info.",
            "Teleprompter overlay (⌘⇧P) that never appears in your recording.",
            "Notifications hidden from recordings by default (optional).",
            "Record button in the editor, Esc to step back, instant-open editor with premium transitions.",
            "New brand icon across the app, Dock and menu bar.",
        ]),
        ReleaseNote(version: "0.1.0", date: "15 July 2026", highlights: [
            "First release: cursor-tracking auto-zoom recording, multi-clip trim and speed, zoom timeline, webcam PiP, click ripples and keystroke overlay.",
            "Premium mesh backgrounds, style presets, background music library.",
            "MP4 and GIF export with functional quality presets.",
        ]),
    ]
}
