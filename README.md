<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/banner.webp">
  <source media="(prefers-color-scheme: light)" srcset="docs/banner-light.webp">
  <img src="docs/banner.webp" alt="glidify" width="480">
</picture>

<br>

a native spotify client for macos, built in swift with swiftui and appkit. no electron.

<p>
  <img src="https://img.shields.io/badge/macos-15.4%2B-18181e?style=flat-square&logo=apple&logoColor=white" alt="macos 15.4+">
  <img src="https://img.shields.io/badge/swift-native-18181e?style=flat-square&logo=swift&logoColor=28a6c4" alt="swift native">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-mit-18181e?style=flat-square&color=28a6c4" alt="mit license"></a>
</p>

[website](https://glidify.de) · [demo](#demo) · [what it does](#what-it-does) · [screenshots](#screenshots) · [install](#install) · [shortcuts](#shortcuts) · [credits](#credits)

<br>

<img src="docs/showcase-hero.png" alt="glidify showcase showing startpage, full-screen player, and album view" width="100%">

</div>

---

## demo

https://github.com/user-attachments/assets/3de0bcf9-f5a2-4fa2-8edf-67ad9f7ea70f

---

## what it does

### built like a real mac app
written in swift — swiftui for the shell, appkit for long lists and smooth scrolling. full liquid glass on macos 26, system blur fallback on macos 15.4 sequoia. dark and light themes, skeleton loaders, a sidebar that collapses into artwork thumbnails, and ui scaling in settings.

### startpage and discovery
switch between `overview`, `mixes & radio`, and `all` tabs. recently played tiles, `daylist`, personal mixes, made for you shelves, and top tracks or artists (`4 weeks`, `6 months`, `1 year`) with per-shelf toggles and artwork saturation controls.

### lyrics in two languages
word-level and line-level synced lyrics in the now playing panel and the full-screen player. falls back to lrclib when spotify has no lyrics, translates on your mac across 25 languages via apple translation (works offline once the pack is downloaded), opens genius notes on click, and includes a downloadable offline sqlite word dictionary.

### soloist playback and connect
stream directly through spotify’s soloist engine or control any spotify connect device on your account, with per-app audio output routing, a six-band equalizer, sleep timer with fade-out, and local files support (flac and more).

### rich library views
album, artist, playlist, search, and favorites views with backdrops sampled from the cover art, popular tracks with play counts, column sorting, and drag-and-drop queue reordering.

---

## screenshots

<details>
<summary>browse all 4 screenshots</summary>
<br>

| full-screen player (dark) | full-screen player (light) |
| :---: | :---: |
| ![full-screen player dark](docs/screenshots/screen-immersive.jpg) | ![full-screen player light](docs/screenshots/screen-immersive-light.jpg) |

| startpage and lyrics panel | album view and backdrop |
| :---: | :---: |
| ![startpage](docs/screenshots/screen-startpage.jpg) | ![album view](docs/screenshots/screen-album.jpg) |

</details>

---

## install

requires **macos 15.4 or newer**, **apple silicon** (`arm64`), and a **spotify premium** account. the full glass look needs macos 26; intel macs are not supported.

### homebrew
```bash
brew tap qupe/tap
brew trust qupe/tap
brew install --cask --no-quarantine glidify
```

`glidify` is ad-hoc signed (not notarized by apple). if you install without `--no-quarantine` and macos blocks the first launch, run `xattr -cr /Applications/Glidify.app`.

### dmg download
grab the latest `.dmg` from [github releases](https://github.com/qupe/Glidify/releases), drag `Glidify.app` into applications, and open it. if gatekeeper blocks it, run `xattr -cr /Applications/Glidify.app` or allow it in system settings → privacy and security.

after the first install, glidify checks github releases for updates once a day and installs signed updates in place.

### from source
needs xcode or apple command line tools (`swiftc`).

```bash
git clone https://github.com/qupe/Glidify.git
cd Glidify
./build-local.sh
```

this builds `Glidify.app`, signs it ad-hoc, and installs it to `/Applications/Glidify.app`.

| option | effect |
| :--- | :--- |
| `./build-local.sh --no-install` | output `build/Glidify.app` without installing |
| `./build-local.sh --debug` | build an unoptimized debug binary |
| `Glidify.xcodeproj` | open in xcode and run the `Glidify` scheme |

### with an ai agent
paste this into your coding agent — it installs the app and checks the setup, you only sign in:

```text
Install and set up Glidify from https://github.com/qupe/Glidify.
Follow `docs/AGENT_SETUP.md`, run `./scripts/install.sh` and `~/.local/bin/glidify doctor`,
apply my preferences via `glidify config set`, and guide me only through manual steps
(Spotify sign-in / optional keys) using `glidify open`.
Never ask me to paste keys or tokens into chat.
If anything fails, check `docs/TROUBLESHOOTING.md`.
```

see [`docs/AGENT_SETUP.md`](docs/AGENT_SETUP.md) for cli commands and [`docs/TROUBLESHOOTING.md`](docs/TROUBLESHOOTING.md) for common fixes.

---

## first launch

1. **connect spotify** — one button, then approve in the browser.
2. **add the player engine** — glidify downloads spotify’s official soloist build. paste a free key from the spotify developer page once (takes a couple of minutes).
3. **pick extras** — lyrics translation, genius notes, discord status, or skip them all.

---

## terminal

control playback from scripts and shortcuts — everything stays on your mac over a private unix socket.

```bash
glidify next
glidify seek +15
glidify volume 60
glidify status --pretty
```

---

## shortcuts

| action | shortcut |
| :--- | :--- |
| play / pause | <kbd>space</kbd> |
| seek `-5s` / `+5s` | <kbd>←</kbd> / <kbd>→</kbd> |
| previous / next track | <kbd>⌘</kbd> <kbd>←</kbd> / <kbd>→</kbd> |
| volume up / down | <kbd>⌘</kbd> <kbd>↑</kbd> / <kbd>↓</kbd> |
| like current track | <kbd>⌘</kbd> <kbd>L</kbd> |
| full-screen player | <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>F</kbd> |
| now playing panel | <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>I</kbd> |
| mini player | <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>M</kbd> |
| toggle sidebar | <kbd>⌃</kbd> <kbd>⌘</kbd> <kbd>S</kbd> |
| search / refresh / settings | <kbd>⌘</kbd> <kbd>F</kbd> · <kbd>⌘</kbd> <kbd>R</kbd> · <kbd>⌘</kbd> <kbd>,</kbd> |
| favorites / playlists / albums / artists | <kbd>⌘</kbd> <kbd>1</kbd> – <kbd>4</kbd> |

---

## credits

glidify is made by **qupe** and builds on [**spotifly**](https://github.com/ralph/Spotifly) by **ralph von der heyden**. thanks to ralph for the swiftui foundation, `connect-state` client, and soloist integration.

released under the [mit license](LICENSE).
