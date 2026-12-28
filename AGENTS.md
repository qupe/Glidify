# Glidify Release Instructions (for agents)

Before tagging or publishing **any** GitHub release (`v*` or `exp-*`), run these checks in order and stop if anything fails:

1. **Bump version & build** in `Glidify.xcodeproj/project.pbxproj` (`MARKETING_VERSION`, `CURRENT_PROJECT_VERSION` across targets) so the release is strictly newer than the last published one.
2. **Run unit tests:**
   ```bash
   xcodebuild test -project Glidify.xcodeproj -scheme Glidify -destination 'platform=macOS,arch=arm64' -only-testing:GlidifyTests
   ```
3. **Run fast pre-build updater check:**
   ```bash
   ./scripts/verify-update-compat.sh --source-only
   ```
4. **Build, archive, DMG, and sign manifest:**
   ```bash
   ./scripts/package-release.sh --build   # add --experimental for exp-*
   ```
5. **Verify two-way auto-update compatibility** (old users → this release, and this release → next release):
   ```bash
   ./scripts/verify-update-compat.sh
   ```
6. **Only after all checks pass** (and with explicit user confirmation), push the commit/tag to GitHub. Never print or commit `~/.config/glidify-release/ed25519.private.b64` or `.credentials.json`.

Note: `.github/workflows/release.yml` also runs `./scripts/verify-update-compat.sh` automatically before publishing the GitHub Release.
