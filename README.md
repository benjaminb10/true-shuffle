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

Before you start, check that you have:

- **A Mac with macOS 14 (Sonoma) or later.**
- **Spotify Premium.** Spotify only lets Premium accounts create developer apps and control playback.
- **Xcode 16 or later**, free on the [Mac App Store](https://apps.apple.com/app/xcode/id497799835). Open it once after installing so it can finish its setup.
- **[Homebrew](https://brew.sh)** and **XcodeGen**: `brew install xcodegen`.
- **About ten minutes.** No paid Apple developer account is needed.

There is no prebuilt download: Spotify requires each person to use their own developer app, so you build True Shuffle with your own Client ID.

## Set it up for yourself

### 1. Create your Spotify developer app

1. Open the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard) and log in with your Spotify account. The first time, accept the developer terms and confirm your email address if Spotify asks.
2. Click **Create app** and fill in the form:
   - **App name:** anything, for example `True Shuffle`
   - **App description:** anything, for example `My own truly random shuffle`
   - **Redirect URI:** `http://127.0.0.1:43821/callback`, then click **Add**. It must match exactly.
   - If the form asks which APIs you plan to use, tick **Web API**.
3. Tick the terms checkbox and click **Save**.

<p align="center"><img src="docs/spotify-create-app.png" width="560" alt="Spotify Create app form filled in"></p>

4. On your new app's page, copy the **Client ID**. You do not need the client secret: the app signs in with OAuth 2 + PKCE, so no secret is ever stored.

<p align="center"><img src="docs/spotify-client-id.png" width="640" alt="Client ID on the app page"></p>

### 2. Build and install the app

```sh
git clone https://github.com/benjaminb10/true-shuffle.git
cd true-shuffle
cp Config/Local.example.xcconfig Config/Local.xcconfig
```

Open `Config/Local.xcconfig` and paste your Client ID:

```
SPOTIFY_CLIENT_ID = your_client_id_here
```

Then build:

```sh
./build.sh --open
```

This generates the Xcode project, builds a Release version, copies it to `/Applications/True Shuffle.app` and launches it.

### 3. Connect and play

1. Click the dice in the menu bar and choose **Connect to Spotify**. Your browser opens Spotify's consent page: click **Agree**.
2. The app reads your Liked Songs (a few seconds for a few thousand songs) and creates a private playlist called *True Shuffle*.
3. Open Spotify on any device, then choose **Play True Shuffle** in the menu. The app turns Spotify's own shuffle off and starts at the top of the bag.

You can also just play the *True Shuffle* playlist from your phone or a speaker. Keep Spotify's shuffle off so the bag order is respected.

### Sharing with friends

A Spotify app in the Personal tier works for up to 5 Spotify accounts. To let a friend use your build, add their name and Spotify email under **User Management** on your app's page. Otherwise, they can follow this guide with their own developer app.

### Troubleshooting

- **Keychain asks for access after each rebuild.** The default build is signed ad hoc. Set `DEVELOPMENT_TEAM` and `CODE_SIGN_IDENTITY` in `Config/Local.xcconfig` to sign with your own Apple certificate (a free Apple ID in Xcode is enough).
- **"INVALID_CLIENT: Invalid redirect URI".** The redirect URI in the Spotify dashboard must be exactly `http://127.0.0.1:43821/callback`, with `127.0.0.1` and not `localhost`.
- **"No active device".** Open Spotify on your Mac or phone first. If nothing is open, the app tries to launch Spotify on your Mac.
- **Can't see the dice?** On a MacBook with a crowded menu bar, the icon can end up hidden behind the notch. Hold ⌘ and drag it to the right, or open *True Shuffle* from Spotlight: reopening the app shows the Up Next window.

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
