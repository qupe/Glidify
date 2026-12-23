# Glidify Troubleshooting & FAQ

Short symptom-to-fix reference for users and AI agents.

## Build & Install

| Symptom | Cause | Fix |
| :--- | :--- | :--- |
| `swiftc not found` | Apple Command Line Tools missing | Run `xcode-select --install`, wait for completion, then re-run `./scripts/install.sh`. |
| `requires macOS 15.4` | OS older than macOS 15.4 (Sequoia) | Stop honestly. Apple Translation and Swift isolated-deinit deployment require macOS 15.4+. Full Liquid Glass runs on macOS 26+; macOS 15 uses the system blur fallback. |
| `requires Apple Silicon (arm64)` | Intel Mac | Stop honestly. Only `arm64` builds are supported. |
| `glidify: command not found` | `~/.local/bin` missing from `PATH` | Call `~/.local/bin/glidify` directly or add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc`. |

## Playback & Soloist

| Symptom | Cause | Fix |
| :--- | :--- | :--- |
| Pressing Play opens `Set Up Soloist` | Soloist has not been configured yet | Run `glidify open soloist` (or press `⌘,` → **Playback**), download the build, paste a key from `developer.spotify.com/dashboard/soloist`, and click **Save and Start**. |
| `waitingForPairing` and phone does not see `Glidify` | VPN or router isolating local Bonjour/mDNS discovery | Temporarily turn off VPN for 10 seconds, verify both Mac and phone share the same Wi-Fi network, select **Glidify** once in the Spotify phone app, then turn VPN back on. |
| `Soloist build has expired` / `soloist_expired: true` | Spotify's Soloist build stops launching 90 days after its build date | Run `glidify open soloist` and click **Download Again** (Glidify also renews automatically during the final 30 days). |
| `download is not signed by Spotify` | Archive tampered with or incomplete download | Retry on a clean connection; never bypass the signature check (`com.spotify.soloist`, team `2FNC3A47ZF`). |
| `Soloist keeps stopping` | Invalid or revoked Soloist key | Re-copy the key from `developer.spotify.com/dashboard/soloist` and update it via **Change…** in Settings → **Playback**. |

## Audio Visualizer & Permissions

| Symptom | Cause | Fix |
| :--- | :--- | :--- |
| Visualizer freezes or asks for permission again after rebuild | Local ad-hoc codesigning (`codesign -s -`) resets macOS `System Audio Recording` TCC permission | Re-grant permission in **System Settings → Privacy & Security → Screen & System Audio Recording** and restart Glidify. |

## Lyrics, Genius & Discord

| Symptom | Cause | Fix |
| :--- | :--- | :--- |
| Genius notes say token missing | No Genius Client Access Token saved | Run `glidify open lyrics`, create a free client at `genius.com/api-clients`, generate a Client Access Token, and paste it in Settings → **Lyrics & Genius**. |
| Discord status stuck on `Waiting for Discord…` | Desktop Discord app is not running locally | Open the Discord desktop app. Glidify connects over local Unix IPC sockets (`discord-ipc-0..9`). |
| Discord status shows `Enter App ID` | Toggle enabled without an Application ID | Run `glidify open integrations`, create an app at `discord.com/developers/applications`, copy the numeric Application ID, and save it in Settings → **Integrations**. |
| Translated subtitles do not match desired language | `lyrics.language` still set to `auto` or another code | Run `glidify config set lyrics.language <code_or_auto>` and `glidify config set lyrics.dual_subtitles true`. |

## Manual Reset of Guided Setup

- Reopen the first-run guide without signing out: `glidify open onboarding` (or **Settings → Integrations → Open Guide**).
