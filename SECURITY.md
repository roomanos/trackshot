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

TrackShot makes one kind of network request: on launch it fetches
`https://roomanos.com/api/appcast` (a small JSON file with the latest version
number) to tell you when an update exists. There is no telemetry, no account
system and no upload of recordings. Bug reports are plain emails that you send
yourself from your mail client.

## Supported versions

Only the latest release receives fixes.
