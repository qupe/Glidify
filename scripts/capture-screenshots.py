#!/usr/bin/env python3
"""Automatically capture real Glidify screenshots and rebuild README showcase assets.

Usage:
  ./scripts/capture-screenshots.py --out-dir build/screenshots [--update-docs] [--no-hero]

Requires Glidify.app installed in /Applications/Glidify.app (built with --capture-screenshots support).
Uses `screencapture -x -o -l <windowID>` from the caller process so Glidify.app itself never
needs Screen Recording permission, and a file handshake inside Glidify so no Accessibility
permission is needed either.
"""

from __future__ import annotations

import argparse
import base64
import json
import subprocess
import sys
import time
from pathlib import Path

from PIL import Image

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_PATH = Path("/Applications/Glidify.app")
DOCS_SHOTS = REPO_ROOT / "docs" / "screenshots"
HERO_OUT = REPO_ROOT / "docs" / "showcase-hero.png"

DOC_TARGETS = [
    ("screen-startpage", "screen-startpage.jpg", (20, 20, 24)),
    ("screen-album", "screen-album.jpg", (20, 20, 24)),
    ("screen-immersive", "screen-immersive.jpg", (20, 20, 24)),
    ("screen-immersive-light", "screen-immersive-light.jpg", (236, 236, 240)),
]


def data_uri(path: Path, mime: str) -> str:
    return f"data:{mime};base64," + base64.b64encode(path.read_bytes()).decode("ascii")


def flatten_to_jpeg(src_png: Path, dst_jpg: Path, size: tuple[int, int], bg_rgb: tuple[int, int, int]) -> None:
    im = Image.open(src_png)
    if im.mode in ("RGBA", "LA"):
        bg = Image.new("RGB", im.size, bg_rgb)
        bg.paste(im, mask=im.getchannel("A"))
        im = bg
    else:
        im = im.convert("RGB")
    if im.size != size:
        im = im.resize(size, Image.Resampling.LANCZOS)
    dst_jpg.parent.mkdir(parents=True, exist_ok=True)
    im.save(dst_jpg, format="JPEG", quality=92, subsampling=0, optimize=True)


def build_showcase_hero(shots_dir: Path, out_path: Path) -> bool:
    try:
        from playwright.sync_api import sync_playwright
    except ModuleNotFoundError:
        print("WARN: playwright not installed in this Python env; skipping showcase-hero.png", file=sys.stderr)
        return False

    immersive = data_uri(shots_dir / "screen-immersive.jpg", "image/jpeg")
    startpage = data_uri(shots_dir / "screen-startpage.jpg", "image/jpeg")
    album = data_uri(shots_dir / "screen-album.jpg", "image/jpeg")

    html = f"""<!doctype html>
<html>
<head>
<meta charset="utf-8">
<style>
  * {{ box-sizing: border-box; margin: 0; padding: 0; }}
  html, body {{
    width: 1360px;
    height: 540px;
    background: transparent;
    overflow: hidden;
  }}
  .stage {{
    position: relative;
    width: 1360px;
    height: 540px;
    background: transparent;
  }}
  .win {{
    position: absolute;
    border-radius: 16px;
    overflow: hidden;
    border: 1px solid rgba(255, 255, 255, 0.16);
    background: #101216;
  }}
  .win img {{
    width: 100%;
    height: 100%;
    object-fit: cover;
    display: block;
  }}
  .win-left {{
    left: 28px;
    top: 86px;
    width: 620px;
    height: 388px;
    box-shadow: 0 26px 56px rgba(0, 0, 0, 0.48);
    transform: perspective(1400px) rotateY(7deg) scale(0.95);
    z-index: 1;
  }}
  .win-right {{
    right: 28px;
    top: 86px;
    width: 620px;
    height: 388px;
    box-shadow: 0 26px 56px rgba(0, 0, 0, 0.48);
    transform: perspective(1400px) rotateY(-7deg) scale(0.95);
    z-index: 1;
  }}
  .win-center {{
    left: 50%;
    top: 26px;
    width: 740px;
    height: 462px;
    transform: translateX(-50%);
    border-color: rgba(255, 255, 255, 0.22);
    box-shadow:
      0 34px 72px rgba(0, 0, 0, 0.65),
      0 0 0 1px rgba(255, 255, 255, 0.08);
    z-index: 3;
  }}
  .win-center::after {{
    content: "";
    position: absolute;
    inset: 0;
    background: linear-gradient(145deg, rgba(255,255,255,0.06) 0%, transparent 38%);
    pointer-events: none;
  }}
</style>
</head>
<body>
  <div class="stage">
    <div class="win win-left"><img src="{startpage}" alt="Startpage"></div>
    <div class="win win-right"><img src="{album}" alt="Album View"></div>
    <div class="win win-center"><img src="{immersive}" alt="Ambient Player"></div>
  </div>
</body>
</html>
"""

    with sync_playwright() as p:
        browser = p.chromium.launch(channel="chrome")
        page = browser.new_page(viewport={"width": 1360, "height": 540}, device_scale_factor=1.0)
        page.set_content(html, wait_until="load")
        page.screenshot(path=str(out_path), omit_background=True)
        browser.close()
    print(f"Hero saved: {out_path} ({out_path.stat().st_size:,} bytes)")
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description="Capture real Glidify screenshots automatically.")
    parser.add_argument("--out-dir", type=Path, default=REPO_ROOT / "build" / "screenshots")
    parser.add_argument("--config", type=Path, default=REPO_ROOT / "scripts" / "screenshots.json", help="JSON shot plan (songs, timecodes, themes, routes, sizes)")
    parser.add_argument("--update-docs", action="store_true", help="Write resized 1024x640 JPEGs to docs/screenshots/ and rebuild docs/showcase-hero.png")
    parser.add_argument("--no-hero", action="store_true", help="Skip composing showcase-hero.png")
    parser.add_argument("--timeout", type=float, default=120.0)
    args = parser.parse_args()

    if not APP_PATH.exists():
        print(f"ERROR: {APP_PATH} not found. Run ./build-local.sh first.", file=sys.stderr)
        return 1

    out_dir = args.out_dir.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    if args.config and args.config.exists():
        (out_dir / "shots.json").write_text(args.config.read_text(encoding="utf-8"), encoding="utf-8")
    ready_file = out_dir / ".ready.json"
    ack_file = out_dir / ".ack"
    ready_file.unlink(missing_ok=True)
    ack_file.unlink(missing_ok=True)

    subprocess.run(["pkill", "-x", "Glidify"], stderr=subprocess.DEVNULL)
    time.sleep(0.6)
    # `-g` keeps Glidify in the background without stealing focus or covering your desktop.
    subprocess.run(
        ["open", "-g", "-a", str(APP_PATH), "--args", "--capture-screenshots", str(out_dir)],
        check=True,
    )

    captured: list[Path] = []
    deadline = time.monotonic() + args.timeout
    try:
        while time.monotonic() < deadline:
            if not ready_file.exists():
                time.sleep(0.08)
                continue
            raw = ready_file.read_text(encoding="utf-8").strip()
            if not raw:
                time.sleep(0.05)
                continue
            msg = json.loads(raw)
            name = msg.get("name", "")
            if name == "DONE":
                ready_file.unlink(missing_ok=True)
                if msg.get("error"):
                    print(f"ERROR from app: {msg['error']}", file=sys.stderr)
                    return 1
                break
            win_id = int(msg["window_id"])
            shot_path = out_dir / f"{name}.png"
            proc = subprocess.run(
                ["/usr/sbin/screencapture", "-x", "-o", f"-l{win_id}", str(shot_path)],
                capture_output=True,
                text=True,
            )
            if proc.returncode != 0:
                print(f"ERROR capturing {name} (win {win_id}): {proc.stderr.strip()}", file=sys.stderr)
                ready_file.unlink(missing_ok=True)
                ack_file.write_text(name, encoding="utf-8")
                return 1
            size = Image.open(shot_path).size
            note = msg.get("note", "")
            extra = f" | {note}" if note else ""
            print(f"Captured {name}.png ({size[0]}x{size[1]}, win {msg.get('w')}x{msg.get('h')}){extra}")
            captured.append(shot_path)
            ready_file.unlink(missing_ok=True)
            ack_file.write_text(name, encoding="utf-8")
        else:
            print("ERROR: timed out waiting for Glidify screenshot handshake.", file=sys.stderr)
            return 1
    finally:
        ready_file.unlink(missing_ok=True)

    time.sleep(0.8)  # Let Glidify finish restoring preferences cleanly

    if args.update_docs:
        for stem, filename, bg in DOC_TARGETS:
            src = out_dir / f"{stem}.png"
            if not src.exists():
                print(f"WARN: missing {src}, skipping {filename}", file=sys.stderr)
                continue
            dst = DOCS_SHOTS / filename
            flatten_to_jpeg(src, dst, (1024, 640), bg)
            print(f"Updated {dst} ({dst.stat().st_size:,} bytes)")
        if not args.no_hero:
            build_showcase_hero(DOCS_SHOTS, HERO_OUT)
    elif not args.no_hero:
        # Also build a preview hero directly inside out_dir
        for stem, filename, bg in DOC_TARGETS:
            src = out_dir / f"{stem}.png"
            if src.exists():
                flatten_to_jpeg(src, out_dir / filename, (1024, 640), bg)
        build_showcase_hero(out_dir, out_dir / "showcase-hero.png")

    print(f"Done ({len(captured)} raw captures in {out_dir}).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
