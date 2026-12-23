# Glidify Agent Setup Guide

Compact, low-token instructions for installing, checking, and configuring Glidify safely with an AI coding agent.

## Security Rules

- Never ask the user to paste Spotify credentials, Soloist keys, Genius tokens, or Discord App IDs into chat.
- Never inspect `~/Library/Application Support/Glidify/.credentials.json` or macOS Keychain items.
- Use `glidify config set` instead of editing `.plist` files directly.
- Never run `sudo` or unreviewed remote scripts.

## Setup Flow

1. **Install app and CLI** (from the repository root):
   ```bash
   ./scripts/install.sh
   ```
   Requires Apple Silicon (`arm64`), macOS 15.4+ (blur fallback on macOS 15, full Liquid Glass on macOS 26+), and `swiftc`. If `scripts/install.sh` fails, jump straight to `docs/TROUBLESHOOTING.md`.

2. **Check status in one call** (boolean flags only, zero secrets):
   ```bash
   ~/.local/bin/glidify doctor
   ```

3. **Apply user preferences live** (only allowlisted keys):
   ```bash
   ~/.local/bin/glidify config list
   ~/.local/bin/glidify config set <key> <value>
   ```
   Common keys:
   - `appearance`: `system|light|dark`
   - `accent`: `white|coral|green|blue|purple|amber`
   - `ui.scale`: `0.85..1.45` (step `0.05`)
   - `bar.tint.enabled`: `true|false`
   - `bar.tint.style`: `prism|aura|horizon|liquidGlass`
   - `lyrics.language`: `auto` or BCP-47 code (`ru`, `en`, `de`, `fr`, `ja`, ...)
   - `lyrics.dual_subtitles`: `true|false`
   - `lyrics.translate_genius`: `true|false`
   - `discord.enabled`: `true|false`
   - `menubar.enabled`: `true|false`
   - `menubar.layout`: `compact|expanded`
   - `shortcuts.global_enabled`: `true|false`
   - `soloist.cache_mb`: `0` (unlimited) or `100..16384`

4. **Control playback over local IPC** (private `0600` Unix socket, zero open TCP ports):
   ```bash
   ~/.local/bin/glidify status --pretty
   ~/.local/bin/glidify play | pause | toggle | next | prev
   ~/.local/bin/glidify seek 90         # or +15 / -10
   ~/.local/bin/glidify volume 60       # or +10 / -10 (omit arg to read)
   ~/.local/bin/glidify shuffle | repeat
   ```

5. **Hand off manual steps cleanly** by opening the exact screen so the user types secrets directly into Glidify:
   - Not signed in (`spotify_signed_in == false`): run `~/.local/bin/glidify open onboarding` and tell the user to click **Connect with Spotify** and approve in the browser.
   - Soloist missing/expired (`soloist_installed == false`, `soloist_expired == true`, or `soloist_key_saved == false`): run `~/.local/bin/glidify open soloist`. Remind them that Spotify's Soloist build expires 90 days after its build date (Glidify auto-renews it during the last 30 days) and that first-time pairing requires picking **Glidify** once in the Spotify phone app on the same Wi-Fi network.
   - Optional Genius token (`genius_token_saved == false`): run `~/.local/bin/glidify open lyrics`.
   - Optional Discord Rich Presence (`discord_app_id_saved == false`): run `~/.local/bin/glidify open integrations`.

6. **Re-check once the user confirms**:
   ```bash
   ~/.local/bin/glidify doctor
   ```

## Exit Criteria

Done when `app_installed`, `spotify_signed_in`, and requested preferences are true/applied, and any unconfigured optional steps have been clearly left to the user with the exact Settings path.
