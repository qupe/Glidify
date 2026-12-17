<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/banner.webp">
  <source media="(prefers-color-scheme: light)" srcset="docs/banner-light.webp">
  <img src="docs/banner.webp" alt="Glidify" width="520">
</picture>

<br>

**A native macOS Spotify client built with SwiftUI and Liquid Glass.**

Fast, lightweight, zero Electron — with Soloist audio playback, Spotify Connect, word-by-word synced lyrics, bilingual subtitles, Genius insights, and an offline dictionary.

![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black?style=flat-square&logo=apple)
![Swift](https://img.shields.io/badge/Swift-5-F05138?style=flat-square&logo=swift&logoColor=white)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg?style=flat-square)](LICENSE)

</div>

---

## Screenshots

<table>
  <tr>
    <td><img src="docs/screenshots/screen-immersive.jpg" alt="Glidify Ambient Player Dark"></td>
    <td><img src="docs/screenshots/screen-immersive-light.jpg" alt="Glidify Ambient Player Light"></td>
  </tr>
  <tr>
    <td align="center"><sub>Ambient Full-Screen Player (Dark)</sub></td>
    <td align="center"><sub>Ambient Full-Screen Player (Light)</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/screen-startpage.jpg" alt="Glidify Startpage"></td>
    <td><img src="docs/screenshots/screen-album.jpg" alt="Glidify Album View"></td>
  </tr>
  <tr>
    <td align="center"><sub>Startpage &amp; Synced Lyrics Inspector</sub></td>
    <td align="center"><sub>Album View &amp; Dynamic Backdrop</sub></td>
  </tr>
</table>

---

## Features

- **Native macOS SwiftUI & Liquid Glass UI** — Adaptive dark and light themes, smooth transitions, skeleton loading states, collapsible library column (down to compact thumbnails), and adjustable UI scaling in Settings.
- **Startpage Discovery** — Liquid Glass `Recently Played` quick-pick tiles, Personal Mixes & daylist, Made For You, Recommended Stations, Your Top Tracks (4 weeks / 6 months / 1 year), Top Artists, and Albums — with individual visibility toggles and resting artwork saturation control in Settings.
- **Rich Artist, Album & Playlist Views** — Gradient backdrops sampled from artwork, Popular tracks with play counts, full library browsing, and drag-and-drop queue reordering.
- **Synced Lyrics & Language Learning** — Word-level and line-level synced lyrics in the Now Playing inspector and Ambient Full-Screen player, inline bilingual EN→RU subtitles, Genius lyric explanations, and an optional downloadable offline EN→RU dictionary (FreeDict/WikiDict SQLite) for instant word lookups.
- **Spotify Playback & Connect** — Plays directly through Spotify's official Soloist runtime or controls any Spotify Connect device on your account, including per-app macOS audio output routing.
- **Keyboard-First Playback** — Priority `Space` (Play / Pause) and `←` / `→` (-5s / +5s Seek) outside text inputs, media keys, miniplayer, `⌘F` search, and `⌘R` refresh.

---

## Requirements

- **macOS 26 (Tahoe)** or newer (Apple Silicon / `arm64`)
- **Spotify Premium** account (required by Spotify's Soloist playback and Connect protocols)
- **Xcode** or **Apple Command Line Tools** (`swiftc`) to build from source

## Build from Source

```bash
git clone https://github.com/qupe/Glidify.git
cd Glidify
./build-local.sh
```

This compiles `Glidify.app`, ad-hoc signs it, and installs it to `/Applications/Glidify.app`.

Use `--no-install` to output into `build/Glidify.app` instead (or `--debug` for a debug build):

```bash
./build-local.sh --no-install
```

You can also open `Glidify.xcodeproj` in Xcode and run the `Glidify` scheme.

## Credits

Glidify is developed by **qupe** and is built on top of [**Spotifly**](https://github.com/ralph/Spotifly) by **Ralph von der Heyden** — a huge thank you to Ralph for creating the original native SwiftUI foundation, `connect-state` client, and Soloist integration.

## License

MIT License — see [`LICENSE`](LICENSE) for details.
