<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/banner.webp">
  <source media="(prefers-color-scheme: light)" srcset="docs/banner-light.webp">
  <img src="docs/banner.webp" alt="Glidify" width="500">
</picture>

<br>

**A native macOS Spotify client built with SwiftUI and Liquid Glass.**

Fast, lightweight, zero Electron — with Soloist audio playback, Spotify Connect, word-by-word synced lyrics, bilingual subtitles, Genius insights, and an offline dictionary.

<br>

![macOS 26+](https://img.shields.io/badge/macOS-26%2B-18181e?style=flat-square&logo=apple&logoColor=white)
![Swift 5](https://img.shields.io/badge/Swift-5-18181e?style=flat-square&logo=swift&logoColor=28a6c4)
![Zero Electron](https://img.shields.io/badge/Runtime-Zero%20Electron-18181e?style=flat-square)
[![License: MIT](https://img.shields.io/badge/License-MIT-18181e?style=flat-square&color=28a6c4)](LICENSE)

<br>

[Features](#features) · [Screenshots](#screenshots) · [Shortcuts](#shortcuts) · [Build](#build) · [Credits](#credits)

<br>

<img src="docs/showcase-hero.png" alt="Glidify — Startpage, Ambient Player, and Album View" width="100%">

</div>

<br>

## Features

| Area | Highlights |
| :--- | :--- |
| **Liquid Glass & macOS Native** | Built purely in SwiftUI for macOS 26 (Tahoe) with Liquid Glass toolbars, `Recently Played` tiles, adaptive dark/light themes, skeleton loading states, collapsible library column, and adjustable UI scaling in Settings. |
| **Startpage & Discovery** | `Overview`, `Mixes & Radio`, and `All` focus tabs featuring Quick Picks, Personal Mixes & daylist, Made For You, Recommended Stations, Top Tracks & Artists (`4 Weeks` / `6 Months` / `1 Year`), plus per-shelf visibility toggles and resting artwork saturation slider. |
| **Synced Lyrics & Learning** | Word-level and line-level synced lyrics in the Now Playing inspector and Ambient Full-Screen player, smooth inline bilingual `EN → RU` subtitles, click-to-open Genius explanations, and an optional downloadable offline FreeDict/WikiDict SQLite dictionary. |
| **Soloist Audio & Connect** | Plays directly via Spotify's official Soloist runtime or controls any active Spotify Connect device on your account, with per-app macOS audio output routing and live beat sync. |
| **Rich Detail Views** | Album, Artist, Playlist, Search, and Favorites views with color-sampled gradient backdrops, popular tracks, play counts, and drag-and-drop queue reordering. |

<br>

## Screenshots

<details>
<summary>View all 4 full-resolution screens (Dark, Light, Startpage, Album)</summary>
<br>

| Ambient Full-Screen (Dark) | Ambient Full-Screen (Light) |
| :---: | :---: |
| ![Ambient Dark](docs/screenshots/screen-immersive.jpg) | ![Ambient Light](docs/screenshots/screen-immersive-light.jpg) |

| Startpage & Lyrics Inspector | Album View & Dynamic Backdrop |
| :---: | :---: |
| ![Startpage](docs/screenshots/screen-startpage.jpg) | ![Album View](docs/screenshots/screen-album.jpg) |

</details>

<br>

## Shortcuts

| Action | Shortcut | Action | Shortcut |
| :--- | :--- | :--- | :--- |
| Play / Pause | <kbd>Space</kbd> | Ambient Full Screen | <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>F</kbd> |
| Seek `-5s` / `+5s` | <kbd>←</kbd> / <kbd>→</kbd> | Now Playing Inspector | <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>I</kbd> |
| Previous / Next Track | <kbd>⌘</kbd> <kbd>←</kbd> / <kbd>→</kbd> | Mini Player | <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>M</kbd> |
| Volume Up / Down | <kbd>⌘</kbd> <kbd>↑</kbd> / <kbd>↓</kbd> | Toggle Sidebar | <kbd>⌃</kbd> <kbd>⌘</kbd> <kbd>S</kbd> |
| Like Current Track | <kbd>⌘</kbd> <kbd>L</kbd> | Search Library | <kbd>⌘</kbd> <kbd>F</kbd> |
| Favorites / Playlists / Albums / Artists | <kbd>⌘</kbd> <kbd>1</kbd>–<kbd>4</kbd> | Refresh / Settings | <kbd>⌘</kbd> <kbd>R</kbd> · <kbd>⌘</kbd> <kbd>,</kbd> |

<br>

## Build

> **Requirements:** macOS 26 (Tahoe) or newer (`arm64`), a **Spotify Premium** account, and Apple Command Line Tools (`swiftc`) or Xcode.

```bash
git clone https://github.com/qupe/Glidify.git
cd Glidify
./build-local.sh
```

Builds `Glidify.app`, signs it ad-hoc, and installs directly into `/Applications/Glidify.app`.

- Build locally without installing (`build/Glidify.app`): `./build-local.sh --no-install`
- Debug build: `./build-local.sh --debug`
- Xcode: open `Glidify.xcodeproj` and run the `Glidify` scheme

<br>

## Credits

Glidify is developed by **qupe** and is built on top of [**Spotifly**](https://github.com/ralph/Spotifly) by **Ralph von der Heyden**. A huge thank you to Ralph for creating the original native SwiftUI foundation, `connect-state` client, and Soloist integration.

## License

Released under the [MIT License](LICENSE).
