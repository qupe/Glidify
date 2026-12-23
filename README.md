<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/banner.webp">
  <source media="(prefers-color-scheme: light)" srcset="docs/banner-light.webp">
  <img src="docs/banner.webp" alt="Glidify" width="480">
</picture>

<br>

A native macOS Spotify client built with SwiftUI and Liquid Glass. Fast, lightweight, no Electron.

<p>
  <img src="https://img.shields.io/badge/macOS-26%2B-18181e?style=flat-square&logo=apple&logoColor=white" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-5-18181e?style=flat-square&logo=swift&logoColor=28a6c4" alt="Swift 5">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-18181e?style=flat-square&color=28a6c4" alt="MIT License"></a>
</p>

[Features](#features) · [Screenshots](#screenshots) · [Shortcuts](#shortcuts) · [Build](#build) · [Credits](#credits)

<br>

<img src="docs/showcase-hero.png" alt="Glidify showcase showing Startpage, Ambient Player, and Album view" width="100%">

</div>

---

## Features

### Native macOS & Liquid Glass
Built in SwiftUI for macOS 26 (Tahoe) with Liquid Glass toolbars, adaptive dark and light themes, skeleton loaders, a sidebar that collapses into artwork thumbnails, and UI scaling in Settings.

### Startpage & Discovery
Switch between `Overview`, `Mixes & Radio`, and `All` tabs. Includes Liquid Glass `Recently Played` tiles, `daylist`, personal mixes, Made For You shelves, and Top Tracks or Artists (`4 Weeks`, `6 Months`, `1 Year`) with per-shelf toggles and artwork saturation controls.

### Synced Lyrics & EN → RU Learning
Word-level and line-level synced lyrics in both the Now Playing inspector and the Ambient full-screen player. Includes optional inline `EN → RU` subtitles, click-to-open Genius notes, and a downloadable offline SQLite word dictionary.

### Soloist Playback & Connect
Stream directly through Spotify's Soloist engine or control any Spotify Connect device on your account, with per-app macOS audio output routing and live beat sync.

### Rich Library Views
Album, Artist, Playlist, Search, and Favorites views feature artwork-sampled gradient backdrops, popular tracks with play counts, and drag-and-drop queue reordering.

---

## Screenshots

<details>
<summary>Browse all 4 screenshots</summary>
<br>

| Ambient Full-Screen (Dark) | Ambient Full-Screen (Light) |
| :---: | :---: |
| ![Ambient Dark](docs/screenshots/screen-immersive.jpg) | ![Ambient Light](docs/screenshots/screen-immersive-light.jpg) |

| Startpage & Lyrics Inspector | Album View & Dynamic Backdrop |
| :---: | :---: |
| ![Startpage](docs/screenshots/screen-startpage.jpg) | ![Album View](docs/screenshots/screen-album.jpg) |

</details>

---

## Shortcuts

| Action | Shortcut |
| :--- | :--- |
| Play / Pause | <kbd>Space</kbd> |
| Seek `-5s` / `+5s` | <kbd>←</kbd> / <kbd>→</kbd> |
| Previous / Next Track | <kbd>⌘</kbd> <kbd>←</kbd> / <kbd>→</kbd> |
| Volume Up / Down | <kbd>⌘</kbd> <kbd>↑</kbd> / <kbd>↓</kbd> |
| Like Current Track | <kbd>⌘</kbd> <kbd>L</kbd> |
| Ambient Full Screen | <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>F</kbd> |
| Now Playing Inspector | <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>I</kbd> |
| Mini Player | <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>M</kbd> |
| Toggle Sidebar | <kbd>⌃</kbd> <kbd>⌘</kbd> <kbd>S</kbd> |
| Search / Refresh / Settings | <kbd>⌘</kbd> <kbd>F</kbd> · <kbd>⌘</kbd> <kbd>R</kbd> · <kbd>⌘</kbd> <kbd>,</kbd> |
| Favorites / Playlists / Albums / Artists | <kbd>⌘</kbd> <kbd>1</kbd> – <kbd>4</kbd> |

---

## Build

Requires **macOS 15.4 (Sequoia)** or newer (`arm64`, full Liquid Glass on **macOS 26+**), a **Spotify Premium** account, and Xcode or Apple Command Line Tools (`swiftc`).

```bash
git clone https://github.com/qupe/Glidify.git
cd Glidify
./build-local.sh
```

This builds `Glidify.app`, signs it ad-hoc, and installs it to `/Applications/Glidify.app`.

| Option | Effect |
| :--- | :--- |
| `./build-local.sh --no-install` | Output `build/Glidify.app` without installing |
| `./build-local.sh --debug` | Build an unoptimized Debug binary |
| `Glidify.xcodeproj` | Open in Xcode and run the `Glidify` scheme |

### Quick Setup with an AI Agent

Paste this into your AI agent:

> Install and set up Glidify from https://github.com/qupe/Glidify.
> Follow `docs/AGENT_SETUP.md`, run `./scripts/install.sh` and `~/.local/bin/glidify doctor`,
> apply my preferences via `glidify config set`, and guide me only through manual steps
> (Spotify sign-in / optional keys) using `glidify open`.
> Never ask me to paste keys or tokens into chat.
> If anything fails, check `docs/TROUBLESHOOTING.md`.

See [`docs/AGENT_SETUP.md`](docs/AGENT_SETUP.md) for CLI commands and [`docs/TROUBLESHOOTING.md`](docs/TROUBLESHOOTING.md) for common fixes.

---

## Credits

Glidify is developed by **qupe** and builds on [**Spotifly**](https://github.com/ralph/Spotifly) by **Ralph von der Heyden**. Thank you to Ralph for creating the native SwiftUI foundation, `connect-state` client, and Soloist integration.

Released under the [MIT License](LICENSE).
