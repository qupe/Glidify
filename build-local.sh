#!/bin/bash
set -euo pipefail

# Build and install Glidify.app from source without requiring full Xcode.
# Usage: ./build-local.sh [--debug] [--no-install]

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_DIR="$REPO_DIR/Glidify"
PBXPROJ="$REPO_DIR/Glidify.xcodeproj/project.pbxproj"

BUILD_CONFIG="Release"
INSTALL_APP=true

for arg in "$@"; do
    case "$arg" in
        --debug) BUILD_CONFIG="Debug" ;;
        --no-install) INSTALL_APP=false ;;
        *)
            echo "Unknown option: $arg" >&2
            echo "Usage: $0 [--debug] [--no-install]" >&2
            exit 1
            ;;
    esac
done

MARKETING_VERSION=$(grep -m1 'MARKETING_VERSION = ' "$PBXPROJ" | sed -E 's/.*= ([^;]+);/\1/' | tr -d '[:space:]')
BUILD_NUMBER=$(grep -m1 'CURRENT_PROJECT_VERSION = ' "$PBXPROJ" | sed -E 's/.*= ([^;]+);/\1/' | tr -d '[:space:]')
MARKETING_VERSION="${MARKETING_VERSION:-2.0.3}"
BUILD_NUMBER="${BUILD_NUMBER:-14}"

WORK_DIR="$(mktemp -d /tmp/glidify-build.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

APP_NAME="Glidify.app"
APP_BUNDLE="$WORK_DIR/$APP_NAME"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "Building Glidify v${MARKETING_VERSION} (${BUILD_NUMBER}) [$BUILD_CONFIG]..."

# Stage Swift sources so we can strip Xcode-only #Preview blocks without touching git-tracked files
STAGE_SRC="$WORK_DIR/src"
mkdir -p "$STAGE_SRC"
SWIFT_FILES=()
while IFS= read -r -d '' file; do
    if [[ "$file" == */Views/ContentView.swift ]]; then
        DEST="$STAGE_SRC/ContentView.swift"
        # Strip #Preview { ... } block which requires Xcode's PreviewsMacros plugin
        awk '/^#Preview[[:space:]]*\{/{skip=1} !skip{print}' "$file" > "$DEST"
        SWIFT_FILES+=("$DEST")
    else
        SWIFT_FILES+=("$file")
    fi
done < <(find "$SRC_DIR" -name '*.swift' -print0)

SDK_PATH="$(xcrun --show-sdk-path --sdk macosx 2>/dev/null || echo "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk")"

SWIFT_FLAGS=(
    -swift-version 5
    -enable-bare-slash-regex
    -enable-upcoming-feature IsolatedDefaultValues
    -default-isolation MainActor
    -enable-upcoming-feature NonisolatedNonsendingByDefault
    -enable-upcoming-feature InferIsolatedConformances
    -enable-upcoming-feature MemberImportVisibility
    -sdk "$SDK_PATH"
    -target arm64-apple-macosx26.0
)

if [[ "$BUILD_CONFIG" == "Debug" ]]; then
    SWIFT_FLAGS+=(-Onone -g -DDEBUG)
else
    SWIFT_FLAGS+=(-O)
fi

swiftc "${SWIFT_FLAGS[@]}" "${SWIFT_FILES[@]}" -o "$MACOS_DIR/Glidify"

# Copy bundle resources
cp "$SRC_DIR/Auth/OAuthSuccess.html" "$RESOURCES_DIR/"
cp "$SRC_DIR/Auth/OAuthFailure.html" "$RESOURCES_DIR/"
for lproj in "$SRC_DIR"/*.lproj; do
    cp -R "$lproj" "$RESOURCES_DIR/"
done

# Build AppIcon.icns from the Graphite Chrome Liquid Glass 1024px icon
ICON_PNG="$SRC_DIR/Glidify.icon/Assets/glidify-icon-graphite-chrome-1024.png"
if [[ ! -f "$ICON_PNG" ]]; then
    echo "Missing app icon at $ICON_PNG" >&2
    exit 1
fi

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
iconutil -c icns "$ICONSET" -o "$RESOURCES_DIR/AppIcon.icns"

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
