#!/usr/bin/env python3
"""Record a real, live-clicked Glidify demo video via ScreenCaptureKit + CGEvent
and compose it on a quiet graphite stage following /unslop (by @heydamir, CC BY 4.0).

Usage:
  ./scripts/make-demo.py                    # record live + compose + encode MP4/WebP/WebM
  ./scripts/make-demo.py --compose-only     # re-compose from existing build/live-demo/raw.mp4
  ./scripts/make-demo.py --skip-webm        # skip VP9 WebM encode
"""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SWIFT_SRC = REPO_ROOT / "scripts" / "live-demo" / "GlidifyLiveDemo.swift"
DEFAULT_OUT = REPO_ROOT / "build" / "live-demo"


def run(cmd: list[str]) -> None:
    print("+", " ".join(cmd), flush=True)
    subprocess.run(cmd, check=True)


def build_binary(out_dir: Path) -> Path:
    bin_path = out_dir / "glidify-live-demo"
    if not bin_path.exists() or SWIFT_SRC.stat().st_mtime > bin_path.stat().st_mtime:
        run([
            "swiftc", "-O", "-parse-as-library",
            str(SWIFT_SRC),
            "-o", str(bin_path),
            "-framework", "ScreenCaptureKit",
            "-framework", "AVFoundation",
            "-framework", "CoreGraphics",
            "-framework", "CoreText",
            "-framework", "CoreImage",
            "-framework", "AppKit",
            "-framework", "ApplicationServices",
        ])
    return bin_path


def probe_duration(video_path: Path) -> float:
    out = subprocess.check_output(
        [
            "ffprobe", "-v", "error",
            "-show_entries", "format=duration",
            "-of", "default=noprint_wrappers=1:nokey=1",
            str(video_path),
        ],
        text=True,
    ).strip()
    return float(out)


def encode_readme_mp4(master: Path, out_mp4: Path, max_mb: float = 9.2) -> None:
    dur = max(1.0, probe_duration(master))
    target_kbps = int((max_mb * 8192) / dur * 0.94)
    video_kbps = max(800, min(6000, target_kbps))
    passlog = out_mp4.parent / "ffmpeg2pass"
    vf = "scale=1280:-2:flags=lanczos,format=yuv420p"
    run([
        "ffmpeg", "-y", "-i", str(master),
        "-vf", vf, "-c:v", "libx264", "-preset", "slow", "-b:v", f"{video_kbps}k",
        "-maxrate", f"{int(video_kbps * 1.25)}k", "-bufsize", f"{video_kbps * 2}k",
        "-pass", "1", "-passlogfile", str(passlog), "-an", "-f", "null", "/dev/null",
    ])
    run([
        "ffmpeg", "-y", "-i", str(master),
        "-vf", vf, "-c:v", "libx264", "-preset", "slow", "-b:v", f"{video_kbps}k",
        "-maxrate", f"{int(video_kbps * 1.25)}k", "-bufsize", f"{video_kbps * 2}k",
        "-pass", "2", "-passlogfile", str(passlog),
        "-movflags", "+faststart", "-an", str(out_mp4),
    ])
    for f in out_mp4.parent.glob("ffmpeg2pass*"):
        f.unlink(missing_ok=True)


def encode_readme_webp(master: Path, out_webp: Path, fps: int = 12, width: int = 960, quality: int = 62) -> None:
    img2webp = shutil.which("img2webp")
    if not img2webp:
        out_gif = out_webp.with_suffix(".gif")
        run([
            "ffmpeg", "-y", "-i", str(master),
            "-vf", "fps=10,scale=840:-2:flags=lanczos,split[s0][s1];[s0]palettegen=max_colors=128[p];[s1][p]paletteuse=dither=bayer",
            "-loop", "0", str(out_gif),
        ])
        return
    tmp_frames = out_webp.parent / "_webp_frames"
    if tmp_frames.exists():
        shutil.rmtree(tmp_frames)
    tmp_frames.mkdir(parents=True, exist_ok=True)
    try:
        run([
            "ffmpeg", "-y", "-i", str(master),
            "-vf", f"fps={fps},scale={width}:-2:flags=lanczos",
            str(tmp_frames / "frame_%04d.png"),
        ])
        frames = sorted(str(p) for p in tmp_frames.glob("frame_*.png"))
        delay_ms = round(1000 / fps)
        run([
            img2webp, "-loop", "0", "-lossy", "-q", str(quality), "-m", "4",
            "-d", str(delay_ms), *frames, "-o", str(out_webp),
        ])
    finally:
        shutil.rmtree(tmp_frames, ignore_errors=True)


def encode_web_webm(master: Path, out_webm: Path) -> None:
    run([
        "ffmpeg", "-y", "-i", str(master),
        "-c:v", "libvpx-vp9", "-crf", "32", "-b:v", "0",
        "-deadline", "good", "-cpu-used", "2", "-row-mt", "1",
        "-pix_fmt", "yuv420p", "-an", str(out_webm),
    ])


def extract_poster(master: Path, out_poster: Path) -> None:
    run(["ffmpeg", "-y", "-ss", "1.4", "-i", str(master), "-frames:v", "1", "-q:v", "2", str(out_poster)])


def main() -> None:
    parser = argparse.ArgumentParser(description="Record real live Glidify clicks and compose an /unslop demo video.")
    parser.add_argument("--out-dir", type=Path, default=DEFAULT_OUT)
    parser.add_argument("--compose-only", action="store_true", help="Skip live recording; re-compose from raw.mp4 + events.json.")
    parser.add_argument("--skip-webm", action="store_true")
    args = parser.parse_args()

    out_dir = args.out_dir.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    binary = build_binary(out_dir)

    raw_mp4 = out_dir / "raw.mp4"
    events_json = out_dir / "events.json"
    master_mp4 = out_dir / "glidify-live-demo-master.mp4"

    if not args.compose_only:
        run([str(binary), "record", "--out", str(out_dir)])
    elif not raw_mp4.is_file() or not events_json.is_file():
        sys.exit(f"ERROR: missing raw.mp4 or events.json in {out_dir}")

    run([str(binary), "compose", "--raw", str(raw_mp4), "--events", str(events_json), "--out", str(master_mp4)])
    encode_readme_mp4(master_mp4, out_dir / "glidify-live-demo.mp4")
    encode_readme_webp(master_mp4, out_dir / "glidify-live-demo.webp")
    extract_poster(master_mp4, out_dir / "glidify-live-demo-poster.jpg")
    if not args.skip_webm:
        encode_web_webm(master_mp4, out_dir / "glidify-live-demo.webm")

    print("\nDone:")
    for p in sorted(out_dir.glob("glidify-live-demo*")):
        if p.is_file():
            print(f"  {p.name}: {p.stat().st_size / (1024 * 1024):.2f} MB")


if __name__ == "__main__":
    main()
