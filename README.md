<div align="center">

<img src="docs/icon.png" width="112" alt="Relay icon">

# Relay

**A light, native Slack client for macOS.**<br>
Channels, threads and messages, and nothing in the way.

![macOS 15+](https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-22262d?style=flat-square&logo=apple&logoColor=white)
[![Blood](https://img.shields.io/badge/written%20in-Blood-b3202c?style=flat-square)](https://blood-lang.org)
[![License: MIT](https://img.shields.io/badge/license-MIT-22262d?style=flat-square)](LICENSE)

[Install](#install) · [Sign in](#sign-in) · [Features](#features) · [Your data](#your-data) · [Limits](#limits) · [Build](#build)

<img src="docs/screenshot.png" alt="A channel with a thread open, on made-up data">

</div>

## Why

A chat stays open all day: it should start at once, stay small and keep out of sight. Relay draws its own window on the
GPU, with no Electron and no web view after the sign-in.

It is written in [Blood](https://blood-lang.org), as [Bolt](https://github.com/NicolaSpadari/bolt),
[Onyx](https://github.com/NicolaSpadari/onyx) and [Terminal](https://github.com/NicolaSpadari/terminal) are.

> [!IMPORTANT]
> Relay is an independent project, not made, endorsed or supported by Slack. It signs in as you and uses the same interface
> as Slack's own client, which is not documented and can change without notice: when that happens, parts of Relay may stop
> working until it is updated. Your workspace may have rules about other clients.

## Features

- **Your sidebar**: starred, your own sections, channels and direct messages, arranged as in Slack, with what is unread and muted.
- **Messages**: formatting, code, link previews, pictures, files, custom emoji, edits, reactions and pins.
- **Threads** beside the conversation, and a list of the ones you follow.
- **Writing**: `@`, `#`, `:` and `/` complete as you type, drafts are kept, files can be dropped or pasted.
- **Live**: new messages, who is typing, who is there, and what you read on another device.
- **Activity, Later, files and search**, with a jump to the message in its place.
- **Notifications** chosen by Slack's own rules, and a Dock badge.
- **Status, away and Do Not Disturb.**
- **More than one workspace.**
- **Panels that go away**: `⌘\` hides the sidebar, `⌘.` opens the details at the right.

## Install

1. Download `Relay.app.zip` from the [latest release](https://github.com/NicolaSpadari/relay/releases/latest), open it and
   drag Relay to Applications.
2. The app is signed but not notarized, so macOS blocks the first launch. Allow it with:

   ```sh
   xattr -dr com.apple.quarantine /Applications/Relay.app
   ```

## Sign in

Press **Sign in to Slack** and use Slack's own page, with your email and the code it sends you. Slack's app does not have to be
installed. Every workspace you are signed in to on that page is added to Relay.

Signing out removes a workspace from this Mac only.

## Your data

- Relay talks to Slack directly: there is no server in between, no analytics and no account of its own.
- The sign-in is kept in the Keychain and is only sent to Slack, over the connections of macOS.
- Names, channels, drafts and settings are in `~/Library/Application Support/Relay`. Messages are not saved; profile photos and
  emoji are cached.

## Limits

Calls, canvases, lists and workflows stay in the browser: Relay opens them there. It needs a Mac with Apple silicon,
and it doesn't update itself.

## Build

It needs an Apple silicon Mac with macOS 15, Blood 0.0.28 and the Xcode Command Line Tools.

```sh
blood test
./script/bundle             # dist/Relay.app and its .zip
./script/bundle --install   # also replaces the one in /Applications and starts it
```

To try it without an account, with made-up people and a temporary HOME:

```sh
blood build relay.main -o target/relay
./script/demo target/relay
```

## Credits

Much of the text layout, the message list and the composer comes from [blood-slack](https://github.com/root-daemon/blood-slack)
by root-daemon. The look follows [Kubyl](https://github.com/BirknerAlex/kubyl) by Alex Birkner. Emoji names come from [emoji-data](https://github.com/iamcal/emoji-data), the icon from
[Teenyicons](https://github.com/teenyicons/teenyicons). All are MIT; their licenses are in `assets/licenses/`.

## License

[MIT](LICENSE)
