# Security Policy

## Reporting a vulnerability

If you find a security problem in TrackShot, please **don't open a public
issue**. Email **info@roomanos.com** with:

- a description of the problem and its impact,
- steps to reproduce (a proof of concept helps),
- the TrackShot version and macOS version.

We'll acknowledge your report as soon as we can, keep you posted while we fix
it, and credit you in the release notes if you'd like.

## What TrackShot does on the network

On its own, TrackShot makes one kind of network request: on launch it fetches
`https://roomanos.com/api/appcast` (a small JSON file with the latest version
number) to tell you when an update exists. There is no telemetry, no account
system and no upload of recordings. Bug reports are plain emails that you send
yourself from your mail client.

If you turn on *Settings → AI Assistants* (off by default), an assistant you
connect can open web pages in a TrackShot window and read the projects in your
library. The app then listens on a Unix socket that only your user account can
open, never on the network. Details in
[docs/AI_ASSISTANTS.md](docs/AI_ASSISTANTS.md).

## Supported versions

Only the latest release receives fixes.
