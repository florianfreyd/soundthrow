# SoundThrow

Send everything your Mac plays to a WiiM speaker over Wi-Fi, with one click. WiiM streamers such as the Ultra have no AirPlay. This gives your Mac a button for them.

- **Any sound:** YouTube, SoundCloud, Bandcamp, games, DJ software.
- **Uncompressed:** 24-bit sound at your Mac's own sample rate. macOS re-times it slightly on the way, which removes a little above 20 kHz, so it is not bit-perfect.
- **Short delay:** about 0.3 s of buffer, or 0.1 s if your Wi-Fi is good. The speaker adds a little of its own.
- **Your volume and mute keys work:** they control the speaker while the sound is there.
- **No audio driver, no account, no cloud.**

## Install

You need macOS 14.4 or newer. Paste this in Terminal:

```
curl -fsSL https://raw.githubusercontent.com/florianfreyd/soundthrow/main/install.sh | bash
```

It builds the app on your Mac, which takes about a minute. The first time you use it, macOS asks to allow system audio recording and local network access. Say yes to both.

## Use it

Click the speaker icon in the menu bar and pick your speaker. Pick "This Mac" to bring the sound back.

Table 1: Other ways to switch

| From | How |
|---|---|
| Any app | Press ⌃⌥⌘S |
| Alfred | Open [SoundThrow.alfredworkflow](https://github.com/florianfreyd/soundthrow/raw/main/alfred/SoundThrow.alfredworkflow), then type `throw` |
| Raycast, Shortcuts, Stream Deck | Open the link `soundthrow://toggle` |
| Terminal | `open soundthrow://toggle` (also `on` and `off`) |

## Good to know

- After you switch, the sound takes a few seconds to arrive, then skips about a second once while the delay is trimmed.
- If the sound cuts out, choose a longer delay in the menu.
- Video runs slightly ahead of the sound.
- For Spotify, use Spotify Connect: the speaker then plays without your Mac.
- The stream is unencrypted on your own network. The app sends it only to a speaker you picked in the menu, and warns you if that speaker's key changes.
- Links such as `soundthrow://on` can start the sound on that speaker. Your browser asks before a website can open one.
- Tested on a WiiM Ultra. Other WiiM and LinkPlay speakers use the same commands and may work. [Tell me](https://github.com/florianfreyd/soundthrow/issues) how yours does.

## How it works

1. A Core Audio process tap copies the Mac's sound and mutes the Mac's own output.
2. The app serves it as a WAV file that never ends, over HTTP.
3. It asks the speaker to play that address, like an internet radio station.
4. The speaker stores about 1.5 s before it starts. The app skips most of that once, which leaves the short delay. It then checks every 5 s. If the speaker ever runs dry, it keeps a slightly longer delay, so "Lowest" settles at what your Wi-Fi can handle.

The log is in `~/Library/Logs/SoundThrow.log`. To change the code, edit the Swift files and run `./test.sh` and `./install.sh`.

## Remove it

```
curl -fsSL https://raw.githubusercontent.com/florianfreyd/soundthrow/main/uninstall.sh | bash
```

MIT license. SoundThrow is an independent project with no link to WiiM or LinkPlay.
