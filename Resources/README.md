# Resources

- `AppIcon.icns` / `AppIcon.iconset/` — the app icon (generated from `Icon/trackshot.svg`).
- `Music/` — **not in the repository.** TrackShot can ship with a small library
  of background-music tracks: put `.mp3` files named `Artist - Title.mp3` in
  `Resources/Music/` and `scripts/build_app.sh` bundles them into the app.
  The *Background Music* picker in the editor lists whatever is there (and always
  lets users add their own file). An optional `CREDITS.txt` is copied along.

The official builds ship without bundled music: the tracks we evaluated are
licensed for use inside videos, not for redistribution in a repository or an app.
If you bundle music in your own build, make sure its license allows that.
