# Glidify Live Demo Recorder

Pure native macOS recorder and full-bleed camera composer (`ScreenCaptureKit` + `CGEvent` + `AVFoundation` + `CoreGraphics`), zero npm dependencies.

## What it does
1. Brings the running `Glidify.app` window onscreen, normalizes its size, and restores its original frame and Space at the end.
2. Moves the real mouse cursor along `cubic-bezier(0.22, 1, 0.36, 1)` and performs real clicks and scrolls across `Startpage`, `Queue`, `Albums`, `Full-screen player`, and `Settings` (`Light` → `Dark`).
3. Captures real 60 fps pixels via `ScreenCaptureKit` (`raw.mp4`) and logs cursor/click telemetry (`events.json`).
4. Composites a full-bleed video in native window aspect ratio (no black bars, no captions, no end card) with C¹-continuous symmetric dolly zoom (`cubic-bezier(0.65, 0, 0.35, 1)` over `0.9s–1.0s`), temporally smoothed cursor, and quiet monochrome click ring.
5. Encodes README MP4 (<10 MB H.264), looping animated WebP (`img2webp`), VP9 WebM, and poster JPEG into `build/live-demo/`.

## Requirements
- macOS 15.4+ with `Glidify.app` running
- Terminal granted **Accessibility** and **Screen Recording** permissions
- `swiftc`, `ffmpeg`, and `img2webp` (optional; falls back to GIF)

## Run
```bash
./scripts/make-demo.py
./scripts/make-demo.py --compose-only
```
