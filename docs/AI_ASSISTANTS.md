# Recording demos with an AI assistant

TrackShot includes an [MCP](https://modelcontextprotocol.io) server, so an
assistant such as Claude can film a website for you: it opens the page, explores
it, writes a shot list, performs it with its own animated pointer, then edits
and exports the video.

> Open example.com, show the pricing page, zoom in on the Pro plan, add short
> captions and export it as a vertical video.

## Set it up

1. TrackShot → Settings → **AI Assistants** → turn on *Let AI assistants record
   web demos*. It is off by default.
2. Connect your assistant. For Claude Code, press **Copy Command** there, or:

   ```bash
   claude mcp add trackshot -- /Applications/TrackShot.app/Contents/MacOS/TrackShot --mcp
   ```

   For clients configured with JSON (Claude Desktop and others):

   ```json
   {
     "mcpServers": {
       "trackshot": {
         "command": "/Applications/TrackShot.app/Contents/MacOS/TrackShot",
         "args": ["--mcp"]
       }
     }
   }
   ```

TrackShot needs its usual Screen Recording permission. If it isn't running, it
is opened when the assistant first uses it.

## Tools

| Tool | What it does |
|---|---|
| `open_page` | opens a page; returns a screenshot and the page's controls |
| `browse` | rehearses steps quickly, without recording |
| `record_demo` | performs a shot list and records it as an editable project |
| `list_projects`, `get_project` | read the library and a project's edit |
| `edit_project` | zooms, captions, cuts, speed, blur, voiceover, avatar, look, music |
| `preview_frame` | one finished frame, so the assistant can check its work |
| `export_video`, `export_status` | MP4 or GIF into `~/Movies/TrackShot Exports/` |
| `close_page` | closes the browser window |

Steps are `goto`, `click`, `hover`, `move`, `type`, `press`, `select`, `scroll`
and `wait`. Each can carry a `hold`, a `zoom` and a `caption`. Page loads longer
than half a second are cut out. The result is a normal project: open it in the
editor and change anything.

## Narration

TrackShot doesn't generate speech, but it takes in what another tool makes. With a
voice service such as ElevenLabs connected to the same assistant, ask for a
narrated video: the assistant has each scene spoken, paces the recording to fit
and adds the audio through `edit_project`, as an https link or a file on your Mac.
Quiet speech is brought up to an even level, and a take that runs across a cut
keeps all its words. You can move, trim or replace the takes in the editor.

## Avatars

An avatar is a presenter in the webcam's place: its mouth follows the voiceover
(or, without one, the recording's own sound), and it blinks and sways a little.
Pick one in the editor under **Camera → Presenter**, or ask the assistant for it by
name; it can sit in a corner, fill the picture for a greeting, or step aside. The
lip sync is worked out from the sound on your Mac, in any language.

TrackShot comes without avatars. Each is a folder in
`~/Library/Application Support/TrackShot/Avatars/`:

| File | What it is |
| --- | --- |
| `avatar.json` | name, picture size, two background colours, and where the mouth and eyes sit |
| `base.png` | the character on a transparent background, mouth shut and eyes open |
| `mouth.png` | a sheet of mouths: columns from shut to open, rows from rounded (o, u) to spread (e, i) |
| `eyes.png` | a row of eyes, from open to shut |

```json
{"name": "Ada", "size": [1600, 1000], "background": ["#0B1E3F", "#1B6F8F"],
 "mouth": {"rect": [718, 412, 228, 294], "open": 7, "wide": 5},
 "eyes": {"rect": [656, 266, 268, 126], "frames": 3}}
```

`rect` is x, y (from the top-left), width and height in `base.png`; every cell of a
sheet has exactly that size. Only use a likeness you have the right to use.

## Good to know

- **Your mouse stays yours.** The pointer in the video is virtual, and the page
  is filmed even while other windows cover it. The red frame and the Stop button
  show that a take is running.
- **Signing in** — do it yourself in the TrackShot browser window; the session is
  remembered. Some providers (Google, for one) refuse to sign in inside embedded
  browsers.
- **Cookie notices** stay in the shot unless they are dismissed first, in `browse`.
- **Limits** — one page at a time; no control inside cross-origin frames or web
  components' shadow DOM except by coordinates; no file uploads or downloads; no
  sound from the page.

## What an assistant can and can't do

While the setting is on, a connected assistant can use web pages in that window
(including sites you are signed in to there), and read, change and export the
projects in your library, frames included. Those go to the assistant's provider
as part of your conversation.

It can't record your screen, camera or microphone, delete recordings or overwrite
exports. The only local files it can open are audio files, to use as narration. The app listens on a Unix socket only your user
account can open, not on the network. Any program running as you can use that
socket, so turn the setting off when you don't need it.
