#!/bin/bash
set -euo pipefail

# Build and install Glidify.app from source without requiring full Xcode.
# Usage: ./build-local.sh [--debug] [--no-install] [--wmo]

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_DIR="$REPO_DIR/Glidify"
PBXPROJ="$REPO_DIR/Glidify.xcodeproj/project.pbxproj"

BUILD_CONFIG="Release"
INSTALL_APP=true
USE_WMO=false

for arg in "$@"; do
    case "$arg" in
        --debug) BUILD_CONFIG="Debug" ;;
        --no-install) INSTALL_APP=false ;;
        --wmo) USE_WMO=true ;;
        *)
            echo "Unknown option: $arg" >&2
            echo "Usage: $0 [--debug] [--no-install] [--wmo]" >&2
            exit 1
            ;;
    esac
done

MARKETING_VERSION=$(grep -m1 'MARKETING_VERSION = ' "$PBXPROJ" | sed -E 's/.*= ([^;]+);/\1/' | tr -d '[:space:]')
BUILD_NUMBER=$(grep -m1 'CURRENT_PROJECT_VERSION = ' "$PBXPROJ" | sed -E 's/.*= ([^;]+);/\1/' | tr -d '[:space:]')
MARKETING_VERSION="${MARKETING_VERSION:-2.1.1}"
BUILD_NUMBER="${BUILD_NUMBER:-16}"

CACHE_ROOT="$REPO_DIR/build/cache"
CACHE_DIR="$CACHE_ROOT/$BUILD_CONFIG"
OBJ_DIR="$CACHE_DIR/obj"
STAGE_SRC="$CACHE_DIR/src"
MOD_CACHE="$CACHE_DIR/ModuleCache"
mkdir -p "$OBJ_DIR" "$STAGE_SRC" "$MOD_CACHE"

WORK_DIR="$(mktemp -d /tmp/glidify-build.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

APP_NAME="Glidify.app"
APP_BUNDLE="$WORK_DIR/$APP_NAME"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "Building Glidify v${MARKETING_VERSION} (${BUILD_NUMBER}) [$BUILD_CONFIG]..."

# Stage Swift sources so we can strip Xcode-only #Preview blocks without touching git-tracked files.
# Only overwrite staged ContentView.swift when its stripped contents change so incremental builds keep its mtime.
SWIFT_FILES=()
while IFS= read -r file; do
    if [[ "$file" == */Views/ContentView.swift ]]; then
        DEST="$STAGE_SRC/ContentView.swift"
        TMP_DEST="$WORK_DIR/ContentView.swift"
        # Strip #Preview { ... } block which requires Xcode's PreviewsMacros plugin
        awk '/^#Preview[[:space:]]*\{/{skip=1} !skip{print}' "$file" > "$TMP_DEST"
        if [[ ! -f "$DEST" ]] || ! cmp -s "$TMP_DEST" "$DEST"; then
            cp "$TMP_DEST" "$DEST"
        fi
        SWIFT_FILES+=("$DEST")
    else
        SWIFT_FILES+=("$file")
    fi
done < <(find "$SRC_DIR" -name '*.swift' | LC_ALL=C sort)

SDK_PATH="$(xcrun --show-sdk-path --sdk macosx 2>/dev/null || echo "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk")"
NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"

SWIFT_FLAGS=(
    -swift-version 5
    -enable-bare-slash-regex
    -enable-upcoming-feature IsolatedDefaultValues
    -default-isolation MainActor
    -enable-upcoming-feature NonisolatedNonsendingByDefault
    -enable-upcoming-feature InferIsolatedConformances
    -enable-upcoming-feature MemberImportVisibility
    -sdk "$SDK_PATH"
    -target arm64-apple-macosx15.4
    -module-cache-path "$MOD_CACHE"
)

if [[ "$BUILD_CONFIG" == "Debug" ]]; then
    SWIFT_FLAGS+=(-Onone -g -DDEBUG)
else
    SWIFT_FLAGS+=(-O)
fi

FLAGS_STAMP="$CACHE_DIR/flags.stamp"
CURRENT_STAMP="${BUILD_CONFIG}|${USE_WMO}|${SDK_PATH}|${SWIFT_FLAGS[*]}"
if [[ ! -f "$FLAGS_STAMP" ]] || [[ "$(cat "$FLAGS_STAMP")" != "$CURRENT_STAMP" ]]; then
    rm -rf "$OBJ_DIR"
    mkdir -p "$OBJ_DIR"
    printf '%s' "$CURRENT_STAMP" > "$FLAGS_STAMP"
fi

# Generate incremental output-file-map.json keyed by absolute source path.
FILE_MAP="$CACHE_DIR/output-file-map.json"
OBJ_LIST="$CACHE_DIR/objects.txt"
python3 - "$FILE_MAP" "$OBJ_DIR" "$OBJ_LIST" "${SWIFT_FILES[@]}" <<'PY'
import hashlib, json, os, sys
map_path, obj_dir, obj_list_path, files = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
master = {"": {"swift-dependencies": os.path.join(obj_dir, "master.swiftdeps")}}
objs = []
for f in files:
    h = hashlib.sha1(f.encode("utf-8")).hexdigest()[:12]
    stem = os.path.splitext(os.path.basename(f))[0]
    base = os.path.join(obj_dir, f"{stem}-{h}")
    master[f] = {
        "object": base + ".o",
        "dependencies": base + ".d",
        "swift-dependencies": base + ".swiftdeps",
        "diagnostics": base + ".dia",
    }
    objs.append(base + ".o")
with open(map_path, "w") as fp:
    json.dump(master, fp, indent=2)
with open(obj_list_path, "w") as fp:
    for o in objs:
        fp.write(o + "\n")
PY

SWIFT_MODULE_OUT="$OBJ_DIR/Glidify.swiftmodule"
if [[ "$USE_WMO" == true && "$BUILD_CONFIG" == "Release" ]]; then
    echo "Compiling with -whole-module-optimization..."
    swiftc \
        "${SWIFT_FLAGS[@]}" \
        -whole-module-optimization \
        -num-threads "$NCPU" \
        -module-name Glidify \
        -emit-module \
        -emit-module-path "$SWIFT_MODULE_OUT" \
        -o "$OBJ_DIR/Glidify-wmo.o" \
        "${SWIFT_FILES[@]}"
    OBJ_FILES=("$OBJ_DIR/Glidify-wmo.o")
else
    swiftc \
        "${SWIFT_FLAGS[@]}" \
        -incremental \
        -enable-batch-mode \
        -j "$NCPU" \
        -module-name Glidify \
        -emit-module \
        -emit-module-path "$SWIFT_MODULE_OUT" \
        -emit-object \
        -output-file-map "$FILE_MAP" \
        "${SWIFT_FILES[@]}"

    OBJ_FILES=()
    while IFS= read -r obj; do
        OBJ_FILES+=("$obj")
    done < "$OBJ_LIST"
fi

swiftc \
    -sdk "$SDK_PATH" \
    -target arm64-apple-macosx15.4 \
    "${OBJ_FILES[@]}" \
    -o "$MACOS_DIR/Glidify"

# Copy bundle resources
cp "$SRC_DIR/Auth/OAuthSuccess.html" "$RESOURCES_DIR/"
cp "$SRC_DIR/Auth/OAuthFailure.html" "$RESOURCES_DIR/"
for lproj in "$SRC_DIR"/*.lproj; do
    cp -R "$lproj" "$RESOURCES_DIR/"
done

# Build AppIcon.icns from the Graphite Chrome Liquid Glass 1024px icon (cached across builds)
ICON_PNG="$SRC_DIR/Glidify.icon/Assets/glidify-icon-graphite-chrome-1024.png"
if [[ ! -f "$ICON_PNG" ]]; then
    echo "Missing app icon at $ICON_PNG" >&2
    exit 1
fi

CACHED_ICNS="$CACHE_ROOT/AppIcon.icns"
if [[ ! -f "$CACHED_ICNS" ]] || [[ "$ICON_PNG" -nt "$CACHED_ICNS" ]]; then
    ICONSET="$WORK_DIR/AppIcon.iconset"
    mkdir -p "$ICONSET"
    sips -z 16 16     "$ICON_PNG" --out "$ICONSET/icon_16x16.png" >/dev/null
    sips -z 32 32     "$ICON_PNG" --out "$ICONSET/icon_16x16@2x.png" >/dev/null
    sips -z 32 32     "$ICON_PNG" --out "$ICONSET/icon_32x32.png" >/dev/null
    sips -z 64 64     "$ICON_PNG" --out "$ICONSET/icon_32x32@2x.png" >/dev/null
    sips -z 128 128   "$ICON_PNG" --out "$ICONSET/icon_128x128.png" >/dev/null
    sips -z 256 256   "$ICON_PNG" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
    sips -z 256 256   "$ICON_PNG" --out "$ICONSET/icon_256x256.png" >/dev/null
    sips -z 512 512   "$ICON_PNG" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
    sips -z 512 512   "$ICON_PNG" --out "$ICONSET/icon_512x512.png" >/dev/null
    cp "$ICON_PNG"                      "$ICONSET/icon_512x512@2x.png"
    iconutil -c icns "$ICONSET" -o "$CACHED_ICNS"
fi
cp "$CACHED_ICNS" "$RESOURCES_DIR/AppIcon.icns"

# Create Info.plist with resolved build variables
sed -e "s/\$(MARKETING_VERSION)/${MARKETING_VERSION}/g" \
    -e "s/\$(CURRENT_PROJECT_VERSION)/${BUILD_NUMBER}/g" \
    "$SRC_DIR/Info.plist" > "$CONTENTS_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$CONTENTS_DIR/Info.plist" >/dev/null 2>&1 || \
    /usr/libexec/PlistBuddy -c "Set :CFBundleIconFile AppIcon" "$CONTENTS_DIR/Info.plist"

printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

# Ad-hoc sign the app bundle
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

if [[ "$INSTALL_APP" == true ]]; then
    TARGET="/Applications/$APP_NAME"
    echo "Installing to $TARGET..."
    rm -rf "$TARGET"
    cp -R "$APP_BUNDLE" "$TARGET"
    touch "$TARGET"
    echo "Installed $TARGET successfully."
else
    mkdir -p "$REPO_DIR/build"
    rm -rf "$REPO_DIR/build/$APP_NAME"
    cp -R "$APP_BUNDLE" "$REPO_DIR/build/$APP_NAME"
    echo "Built $REPO_DIR/build/$APP_NAME successfully."
fi
