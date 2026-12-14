<p align="center"><img src="docs/icon.png" width="128" alt="True Shuffle icon"></p>

<h1 align="center">True Shuffle</h1>

<p align="center">A tiny macOS menu bar app that plays your Spotify Liked Songs in a truly random order, without repeats.</p>

---

Spotify's shuffle keeps coming back to the same few songs, even when you have thousands of Liked Songs. True Shuffle works like drawing from a bag: every liked song gets played once, in a random order, before any song can come back. Quitting the app, restarting your Mac or listening on your phone does not reset the bag.

<p align="center">
  <img src="docs/menu.png" width="360" alt="Menu bar menu">
  &nbsp;&nbsp;
  <img src="docs/up-next.png" width="380" alt="Up Next window">
</p>

## How it works

- **The bag.** The app reads all your Liked Songs and shuffles them with a Fisher-Yates shuffle driven by a cryptographically secure random generator (`SecRandomCopyBytes`). Songs are drawn without replacement.
- **It remembers.** The bag is saved to disk, so a song you already heard stays out until every other song has played. When the bag is empty, a new round starts, and the songs you heard most recently are kept out of the first half of the new round.
- **New likes join in.** A song you like later is slipped into the remaining bag at a random position.
- **Listening anywhere counts.** The app watches what is playing and your recently played history, so songs you hear on your phone or a speaker also leave the bag.
- **A real playlist.** It keeps a private playlist called *True Shuffle* on your account filled with the next 100 songs of the bag, in bag order. You can play it from any Spotify app, on any device. Keep Spotify's own shuffle off.
- **Up Next.** The menu shows the next three songs. *View and Reorder…* opens a window where you can drag songs to change the order, play one right away or skip one for this round. The playlist follows.

## Requirements

- macOS 14 or later
- Spotify Premium (needed to control playback and to create a Spotify developer app)
- Your own Spotify developer app (free, takes two minutes, see below)
- Xcode 16 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

## Setup

1. Go to the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard) and create an app.
   - Redirect URI: `http://127.0.0.1:43821/callback`
   - The Personal tier is enough. It allows up to 5 Spotify users, so you can share your build with a few friends by adding them under *User Management*.
2. Copy the config template and paste your Client ID:
   ```sh
   cp Config/Local.example.xcconfig Config/Local.xcconfig
   ```
   No client secret is needed: the app signs in with OAuth 2 + PKCE.
3. Build and install:
   ```sh
   ./build.sh --open
   ```
   This generates the Xcode project, builds a Release version, copies it to `/Applications/True Shuffle.app` and launches it.
4. Click the dice in the menu bar and choose **Connect to Spotify**.

By default the app is signed ad hoc, so macOS may ask for Keychain access again after a rebuild. Set `DEVELOPMENT_TEAM` and `CODE_SIGN_IDENTITY` in `Config/Local.xcconfig` to sign with your own certificate and avoid that.

**Can't see the dice?** On a MacBook with a crowded menu bar, the icon can end up hidden behind the notch. Hold ⌘ and drag it to the right, or open *True Shuffle* from Spotlight: reopening the app shows the Up Next window.

## Privacy

Everything stays on your Mac. Tokens are stored in the macOS Keychain, the bag in `~/Library/Application Support/True Shuffle/state.json`, and a small log in `~/Library/Logs/TrueShuffle.log`. The app only talks to Spotify.

Spotify refresh tokens for Personal apps expire after 180 days. When that happens, the menu shows *Connect to Spotify* again.

## Command line

The same binary has a few commands, handy for debugging:

```sh
"/Applications/True Shuffle.app/Contents/MacOS/True Shuffle" --cli status
```

Available commands: `status`, `login`, `sync`, `sync-full`, `tick`, `play`, `next`, `reset`, `playlist`, `recent`, `player`, `move A B`, `skiptrack I`.

## Project layout

| File | What it does |
| --- | --- |
| `TrueShuffle/Sources/Bag.swift` | The shuffle bag, the random generator, saved state |
| `TrueShuffle/Sources/Engine.swift` | Library sync, play tracking, playlist upkeep, playback |
| `TrueShuffle/Sources/SpotifyAPI.swift` | Web API client with rate limit handling |
| `TrueShuffle/Sources/Auth.swift` | PKCE sign-in, loopback server, Keychain |
| `TrueShuffle/Sources/App.swift` | Menu bar UI, Up Next window, command line |

## Disclaimer

True Shuffle is an independent project. It is not affiliated with, endorsed or sponsored by Spotify. Spotify is a trademark of Spotify AB. Song data comes from the Spotify Web API.

## License

[MIT](LICENSE)
