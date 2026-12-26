#!/bin/bash
set -euo pipefail

# Build a clean drag-to-Applications .dmg for Glidify.
# Usage:
#   ./scripts/build-dmg.sh [--no-build] [--app PATH] [--out PATH]

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PBXPROJ="$REPO_DIR/Glidify.xcodeproj/project.pbxproj"

RUN_BUILD=true
APP_PATH="$REPO_DIR/build/Glidify.app"
OUT_PATH=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-build)
            RUN_BUILD=false
            ;;
        --app)
            APP_PATH="$2"
            RUN_BUILD=false
            shift
            ;;
        --out)
            OUT_PATH="$2"
            shift
            ;;
        *)
            echo "Unknown option: $1" >&2
            echo "Usage: $0 [--no-build] [--app PATH] [--out PATH]" >&2
            exit 1
            ;;
    esac
    shift
done

if [[ "$RUN_BUILD" == true ]]; then
    "$REPO_DIR/build-local.sh" --no-install
fi

if [[ ! -d "$APP_PATH" ]]; then
    echo "App bundle not found: $APP_PATH" >&2
    exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PATH/Contents/Info.plist" 2>/dev/null || grep -m1 'MARKETING_VERSION = ' "$PBXPROJ" | sed -E 's/.*= ([^;]+);/\1/' | tr -d '[:space:]')"
BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_PATH/Contents/Info.plist" 2>/dev/null || grep -m1 'CURRENT_PROJECT_VERSION = ' "$PBXPROJ" | sed -E 's/.*= ([^;]+);/\1/' | tr -d '[:space:]')"

OUT_DIR="$REPO_DIR/build/release"
mkdir -p "$OUT_DIR"
if [[ -z "$OUT_PATH" ]]; then
    OUT_PATH="$OUT_DIR/Glidify-${VERSION}-b${BUILD}-arm64.dmg"
fi

VOL_NAME="Glidify"
WIN_W=620
WIN_H=340
ICON_SIZE=128
APP_X=162
APP_Y=136
APPS_X=458
APPS_Y=136

WORK_DIR="$(mktemp -d /tmp/glidify-dmg.XXXXXX)"
MOUNT_DIR=""
cleanup() {
    if [[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]]; then
        hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || hdiutil detach "$MOUNT_DIR" -force -quiet 2>/dev/null || true
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

STAGE_DIR="$WORK_DIR/stage"
mkdir -p "$STAGE_DIR/.background"

# Copy app preserving extended attributes/signatures, add Applications drop target.
cp -R "$APP_PATH" "$STAGE_DIR/Glidify.app"
ln -s /Applications "$STAGE_DIR/Applications"

# Volume icon from the app bundle icon.
if [[ -f "$APP_PATH/Contents/Resources/AppIcon.icns" ]]; then
    cp "$APP_PATH/Contents/Resources/AppIcon.icns" "$STAGE_DIR/.VolumeIcon.icns"
fi

# Generate calm graphite 2x Retina background (1320x840) matching glidify.de.
BG_PNG="$STAGE_DIR/.background/background.png"
PY_BIN="python3"
for candidate in "${DMG_DS_PYTHON:-}" "$REPO_DIR/../.venv/bin/python" "python3"; do
    if [[ -n "$candidate" ]] && "$candidate" -c "import PIL" >/dev/null 2>&1; then
        PY_BIN="$candidate"
        break
    fi
done

if "$PY_BIN" -c "import PIL" >/dev/null 2>&1; then
    "$PY_BIN" - "$BG_PNG" "$WIN_W" "$WIN_H" "$APP_X" "$APP_Y" "$APPS_X" "$APPS_Y" "$VERSION" <<'PY'
import sys
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

out, win_w, win_h, app_x, app_y, apps_x, apps_y, version = (
    sys.argv[1],
    int(sys.argv[2]),
    int(sys.argv[3]),
    int(sys.argv[4]),
    int(sys.argv[5]),
    int(sys.argv[6]),
    int(sys.argv[7]),
    sys.argv[8],
)

# Draw at 4x then downsample to 2x (144 DPI) for razor-sharp anti-aliased strokes.
ss = 4
W, H = win_w * ss, win_h * ss
bg = (25, 24, 23)       # #191817 matching glidify.de charcoal
sand = (182, 167, 151)  # #b6a797 warm sand accent
muted = (110, 103, 96)  # #6e6760 quiet meta

img = Image.new("RGB", (W, H), bg)
draw = ImageDraw.Draw(img)

# Crisp thin warm-sand arrow centered between Glidify.app and Applications.
mid_y = (app_y + 2) * ss
x1 = (app_x + 88) * ss
x2 = (apps_x - 88) * ss
stroke = int(2.6 * ss)
head = int(12 * ss)
draw.line([(x1, mid_y), (x2, mid_y)], fill=sand, width=stroke)
draw.line([(x2 - head, mid_y - head), (x2, mid_y)], fill=sand, width=stroke)
draw.line([(x2 - head, mid_y + head), (x2, mid_y)], fill=sand, width=stroke)
# Round joint at arrow tip for clean geometry.
r = stroke // 2
draw.ellipse([(x2 - r, mid_y - r), (x2 + r, mid_y + r)], fill=sand)

def load_font(size_px: int):
    for p in (
        "/System/Library/Fonts/SFNS.ttf",
        "/System/Library/Fonts/Helvetica.ttc",
        "/System/Library/Fonts/Supplemental/Arial.ttf",
    ):
        if Path(p).is_file():
            try:
                return ImageFont.truetype(p, size_px)
            except OSError:
                continue
    return ImageFont.load_default()

sub_font = load_font(22 * ss)
meta_font = load_font(11 * ss)

# Lowercase instruction line matching glidify.de aesthetic.
draw.text(
    (win_w * ss / 2, (win_h - 68) * ss),
    "drag the icon into the folder",
    fill=sand,
    font=sub_font,
    anchor="mm",
)
draw.text(
    (win_w * ss / 2, (win_h - 32) * ss),
    f"glidify v{version}  ·  macos 15.4+  ·  apple silicon",
    fill=muted,
    font=meta_font,
    anchor="mm",
)

# Downsample to 2x Retina (144 DPI -> maps cleanly onto win_w x win_h points in Finder).
out_img = img.resize((win_w * 2, win_h * 2), Image.Resampling.LANCZOS)
out_img.save(out, format="PNG", dpi=(144, 144))
PY
else
    echo "Warning: Pillow not found; skipping custom DMG background image." >&2
    BG_PNG=""
fi

# Calculate RW image size with headroom for HFS+ metadata.
STAGE_MB="$(du -sm "$STAGE_DIR" | awk '{print $1}')"
DMG_MB=$((STAGE_MB + 36))
RW_DMG="$WORK_DIR/rw.dmg"

hdiutil create \
    -srcfolder "$STAGE_DIR" \
    -volname "$VOL_NAME" \
    -fs HFS+ \
    -fsargs "-c c=64,a=16,e=16" \
    -format UDRW \
    -size "${DMG_MB}m" \
    "$RW_DMG" >/dev/null

# Attach RW DMG and configure Finder window layout.
ATTACH_OUT="$(hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG")"
MOUNT_DIR="$(echo "$ATTACH_OUT" | awk '/\/Volumes\// {for (i=3;i<=NF;i++) printf "%s%s", $i, (i<NF?" ":""); print ""}' | tail -n1)"
if [[ -z "$MOUNT_DIR" || ! -d "$MOUNT_DIR" ]]; then
    echo "Failed to determine mount directory from hdiutil attach output:" >&2
    echo "$ATTACH_OUT" >&2
    exit 1
fi

if [[ -f "$MOUNT_DIR/.VolumeIcon.icns" && -x /usr/bin/SetFile ]]; then
    /usr/bin/SetFile -a C "$MOUNT_DIR"
    /usr/bin/SetFile -a V "$MOUNT_DIR/.VolumeIcon.icns"
fi

DS_PY="${DMG_DS_PYTHON:-python3}"
BG_IN_DMG=""
if [[ -n "$BG_PNG" && -f "$MOUNT_DIR/.background/background.png" ]]; then
    BG_IN_DMG="$MOUNT_DIR/.background/background.png"
fi
if "$DS_PY" -c "import ds_store, mac_alias" >/dev/null 2>&1; then
    echo "Writing Finder layout via ds_store..."
    "$DS_PY" - "$MOUNT_DIR" "$BG_IN_DMG" "$WIN_W" "$WIN_H" "$ICON_SIZE" "$APP_X" "$APP_Y" "$APPS_X" "$APPS_Y" <<'PY'
import sys
from ds_store import DSStore
from mac_alias import Alias

mount_dir, bg_file, win_w, win_h, icon_sz, app_x, app_y, apps_x, apps_y = (
    sys.argv[1],
    sys.argv[2],
    int(sys.argv[3]),
    int(sys.argv[4]),
    int(sys.argv[5]),
    int(sys.argv[6]),
    int(sys.argv[7]),
    int(sys.argv[8]),
    int(sys.argv[9]),
)

ds_path = f"{mount_dir}/.DS_Store"
with DSStore.open(ds_path, "w+") as d:
    d["."]["vSrn"] = ("long", 1)
    d["."]["vstl"] = ("type", b"icnv")
    d["."]["bwsp"] = {
        "ContainerShowSidebar": False,
        "ShowPathbar": False,
        "ShowSidebar": False,
        "ShowStatusBar": False,
        "ShowTabView": False,
        "ShowToolbar": False,
        "WindowBounds": f"{{{{240, 160}}, {{{win_w}, {win_h + 28}}}}}",
    }
    icvp = {
        "arrangeBy": "none",
        "axTextSize": 13.0,
        "backgroundColorBlue": 23.0 / 255.0,
        "backgroundColorGreen": 24.0 / 255.0,
        "backgroundColorRed": 25.0 / 255.0,
        "backgroundType": 0,
        "gridOffsetX": 0.0,
        "gridOffsetY": 0.0,
        "gridSpacing": 100.0,
        "iconSize": float(icon_sz),
        "labelOnBottom": True,
        "scrollPositionX": 0.0,
        "scrollPositionY": 0.0,
        "showIconPreview": True,
        "showItemInfo": False,
        "textSize": 13.0,
        "viewOptionsVersion": 1,
    }
    if bg_file:
        icvp["backgroundType"] = 2
        icvp["backgroundImageAlias"] = Alias.for_file(bg_file).to_bytes()
    d["."]["icvp"] = icvp
    d["Glidify.app"]["Iloc"] = (app_x, app_y)
    d["Applications"]["Iloc"] = (apps_x, apps_y)
PY
else
    # Fallback via Finder AppleScript when ds_store is not installed.
    osascript - "$VOL_NAME" "$MOUNT_DIR" "$WIN_W" "$WIN_H" "$ICON_SIZE" "$APP_X" "$APP_Y" "$APPS_X" "$APPS_Y" "$BG_PNG" <<'APPLESCRIPT' || echo "Warning: Finder layout script did not complete cleanly; continuing." >&2
on run argv
    set volName to item 1 of argv
    set mountDir to item 2 of argv
    set winW to (item 3 of argv) as integer
    set winH to (item 4 of argv) as integer
    set iconSz to (item 5 of argv) as integer
    set appX to (item 6 of argv) as integer
    set appY to (item 7 of argv) as integer
    set appsX to (item 8 of argv) as integer
    set appsY to (item 9 of argv) as integer
    set bgPath to item 10 of argv

    tell application "Finder"
        tell disk volName
            open
            delay 0.5
            set current view of container window to icon view
            set toolbar visible of container window to false
            set statusbar visible of container window to false
            set pathbar visible of container window to false
            set sidebar width of container window to 0
            set the bounds of container window to {240, 160, 240 + winW, 160 + winH + 28}
            set opts to the icon view options of container window
            set arrangement of opts to not arranged
            set icon size of opts to iconSz
            set text size of opts to 13
            if bgPath is not "" then
                set bgAlias to (POSIX file (mountDir & "/.background/background.png")) as alias
                set background picture of opts to bgAlias
            end if
            set position of item "Glidify.app" of container window to {appX, appY}
            set position of item "Applications" of container window to {appsX, appsY}
            update without registering applications
            delay 2
            close
        end tell
    end tell
end run
APPLESCRIPT
fi

if [[ -d "$MOUNT_DIR/.background" && -x /usr/bin/SetFile ]]; then
    /usr/bin/SetFile -a V "$MOUNT_DIR/.background"
fi

if [[ -n "$BG_PNG" ]]; then
    python3 - "$MOUNT_DIR/.DS_Store" "$ICON_SIZE" <<'PY'
import plistlib, sys
ds_path, expected_icon = sys.argv[1], float(sys.argv[2])
data = open(ds_path, "rb").read()
idx, found_bg, found_icon = 0, False, False
while True:
    i = data.find(b"bplist00", idx)
    if i == -1:
        break
    for end in range(i + 16, min(len(data) + 1, i + 8192)):
        try:
            obj = plistlib.loads(data[i:end])
            if isinstance(obj, dict) and "backgroundType" in obj:
                if obj.get("backgroundType") == 2 and isinstance(obj.get("backgroundImageAlias"), (bytes, bytearray)):
                    found_bg = True
                if obj.get("iconSize") == expected_icon:
                    found_icon = True
            break
        except Exception:
            continue
    idx = i + 8
if not found_bg:
    raise SystemExit("ERROR: DMG .DS_Store is missing backgroundType=2 / backgroundImageAlias!")
if not found_icon:
    raise SystemExit(f"ERROR: DMG .DS_Store iconSize != {expected_icon}!")
print("Verified DMG .DS_Store: background image linked and icon size matches.")
PY
fi

sync
sleep 1
hdiutil detach "$MOUNT_DIR" -quiet
MOUNT_DIR=""

rm -f "$OUT_PATH"
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$OUT_PATH" >/dev/null
hdiutil verify "$OUT_PATH" >/dev/null

SHA256="$(shasum -a 256 "$OUT_PATH" | awk '{print tolower($1)}')"
SIZE_MB="$(du -h "$OUT_PATH" | awk '{print $1}')"
echo "Built DMG:"
echo "  Path:   $OUT_PATH"
echo "  Size:   $SIZE_MB"
echo "  SHA256: $SHA256"
