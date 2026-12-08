# Contributing to TrackShot

Thanks for wanting to help! TrackShot is a free, MIT-licensed macOS app and
every kind of contribution is welcome — bug reports, ideas, docs, tests and code.

## Reporting bugs and asking for features

Open an issue at <https://github.com/olmeca2005/trackshot/issues>. For a bug,
please include:

- your macOS version and Mac model (Apple Silicon or Intel),
- the TrackShot version (Settings → About),
- what you did, what you expected, and what happened,
- if it's a crash, the report from `~/Library/Logs/DiagnosticReports/TrackShot*`.

*Help → Report a Bug…* in the app prepares an email with the same details if you
prefer that. **Security problems:** please don't open a public issue — see
[SECURITY.md](SECURITY.md).

## Setting up

You need macOS 14+ and the full Xcode app (not only the Command Line Tools).

```bash
git clone https://github.com/olmeca2005/trackshot.git && cd trackshot
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

swift build                         # compile
swift test                          # run the tests
./scripts/build_app.sh --launch     # bundle, sign, and open build/TrackShot.app
```

A few things that will save you an afternoon:

- **Always start the app with `open build/TrackShot.app`.** If you run the
  binary from a terminal, macOS attributes the Screen Recording permission to the
  terminal and TrackShot's capture fails with "permission denied" even though
  it looks allowed in System Settings.
- **Keep signing with the same identity.** macOS stores Screen Recording and
  Input Monitoring permission per code signature; an ad-hoc build gets a new
  identity on every build and asks again.
- `build_app.sh` also refreshes `/Applications/TrackShot.app` when that exists,
  so the Dock icon is never stale. If you have the official app installed and
  want to keep it untouched, build with `NO_INSTALL=1 ./scripts/build_app.sh`.
- `Package.swift` links `AVKit` explicitly. Don't remove it — without it the
  app aborts the moment a `VideoPlayer` appears, with no crash report.
  `AVKitLinkTests` and `build_app.sh` both guard this.

## Tests

`swift test` runs the render pipeline end to end on synthetic recordings
(no screen permission needed): zoom camera, compositing, export, GIF, import,
timeline editing, voice-over, and more. Please add or update a test when you
fix a bug or add behaviour that can be checked without a real screen — the
tests in `Tests/TrackShotTests/` show the patterns (most build a small synthetic
`.mov` and assert on the rendered frames).

Rendering tests are sensitive to GPU pressure. Keep new export tests on the
low-priority / throttled paths the existing ones use.

## Pull requests

- Keep a PR focused on one change; a short description of *why* helps more than
  a long one of *what*.
- Match the style of the code around you. Comments explain intent and
  gotchas, not what the next line does.
- UI text is English. Follow the existing tone: plain, specific, no hype.
- Run `swift build` and `swift test` before you push.
- Anything user-visible gets a line in `Sources/TrackShot/Models/ReleaseNotes.swift`
  under the next version (maintainers handle the version bump itself).

## Good places to start

- Anything marked *good first issue* in the tracker.
- More tests around timeline editing and the export pipeline.
- Accessibility: VoiceOver labels and keyboard navigation in the editor.
- Localization — the app is English-only today and strings are inline, so the
  first step would be a proposal for how to extract them.
- Docs: the user guide always welcomes screenshots and clearer wording.

## Releases

Official builds are produced, signed and notarized by the maintainers
(see [RELEASE.md](RELEASE.md)). You don't need an Apple Developer account to
contribute.

By contributing you agree that your contribution is licensed under the
[MIT License](LICENSE).
