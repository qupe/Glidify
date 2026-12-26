#!/bin/bash
set -euo pipefail

# Package and optionally Ed25519-sign a Glidify release archive + update-manifest.json.
# Usage:
#   ./scripts/package-release.sh --init-key [dir]
#   ./scripts/package-release.sh --build [--tag v2.1.0] [--experimental] [--notes-file FILE] [--key FILE]

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PBXPROJ="$REPO_DIR/Glidify.xcodeproj/project.pbxproj"

MODE="build"
KEY_DIR="${HOME}/.config/glidify-release"
KEY_FILE=""
TAG=""
CHANNEL="stable"
NOTES_FILE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --init-key)
            MODE="init-key"
            if [[ $# -gt 1 && "$2" != --* ]]; then
                KEY_DIR="$2"
                shift
            fi
            ;;
        --build)
            MODE="build"
            ;;
        --tag)
            TAG="$2"
            shift
            ;;
        --experimental)
            CHANNEL="experimental"
            ;;
        --notes-file)
            NOTES_FILE="$2"
            shift
            ;;
        --key)
            KEY_FILE="$2"
            shift
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
    shift
done

if [[ "$MODE" == "init-key" ]]; then
    mkdir -p "$KEY_DIR"
    PRIV="$KEY_DIR/ed25519.private.b64"
    PUB="$KEY_DIR/ed25519.public.b64"
    if [[ -f "$PRIV" ]]; then
        echo "Private key already exists at $PRIV" >&2
        exit 1
    fi
    swift - "$PRIV" "$PUB" <<'SWIFT'
import CryptoKit
import Foundation

let args = CommandLine.arguments
let key = Curve25519.Signing.PrivateKey()
let privB64 = key.rawRepresentation.base64EncodedString()
let pubB64 = key.publicKey.rawRepresentation.base64EncodedString()
try Data((privB64 + "\n").utf8).write(to: URL(fileURLWithPath: args[1]), options: .atomic)
try Data((pubB64 + "\n").utf8).write(to: URL(fileURLWithPath: args[2]), options: .atomic)
print("Public key (paste into AppUpdater.ed25519PublicKeyBase64):")
print(pubB64)
SWIFT
    chmod 600 "$PRIV"
    chmod 644 "$PUB"
    echo "Saved private key to $PRIV (keep secret; store in GitHub Secret GLIDIFY_RELEASE_ED25519_PRIVATE_KEY)."
    exit 0
fi

VERSION="$(grep -m1 'MARKETING_VERSION = ' "$PBXPROJ" | sed -E 's/.*= ([^;]+);/\1/' | tr -d '[:space:]')"
BUILD="$(grep -m1 'CURRENT_PROJECT_VERSION = ' "$PBXPROJ" | sed -E 's/.*= ([^;]+);/\1/' | tr -d '[:space:]')"
MIN_MACOS="15.4"
if [[ -z "$TAG" ]]; then
    if [[ "$CHANNEL" == "experimental" ]]; then
        TAG="exp-${VERSION}-b${BUILD}"
    else
        TAG="v${VERSION}"
    fi
fi

"$REPO_DIR/build-local.sh" --no-install --wmo

OUT_DIR="$REPO_DIR/build/release"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

ASSET_NAME="Glidify-${VERSION}-b${BUILD}-arm64.tar.gz"
ARCHIVE_PATH="$OUT_DIR/$ASSET_NAME"
tar -czf "$ARCHIVE_PATH" -C "$REPO_DIR/build" Glidify.app

DMG_NAME="Glidify-${VERSION}-b${BUILD}-arm64.dmg"
DMG_PATH="$OUT_DIR/$DMG_NAME"
"$REPO_DIR/scripts/build-dmg.sh" --no-build --app "$REPO_DIR/build/Glidify.app" --out "$DMG_PATH"

SHA256="$(shasum -a 256 "$ARCHIVE_PATH" | awk '{print tolower($1)}')"
PUBLISHED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

NOTES=""
if [[ -n "$NOTES_FILE" && -f "$NOTES_FILE" ]]; then
    NOTES="$(cat "$NOTES_FILE")"
fi

PRIV_B64="${GLIDIFY_RELEASE_ED25519_PRIVATE_KEY:-}"
if [[ -z "$PRIV_B64" && -n "$KEY_FILE" && -f "$KEY_FILE" ]]; then
    PRIV_B64="$(tr -d '[:space:]' < "$KEY_FILE")"
elif [[ -z "$PRIV_B64" && -f "$HOME/.config/glidify-release/ed25519.private.b64" ]]; then
    PRIV_B64="$(tr -d '[:space:]' < "$HOME/.config/glidify-release/ed25519.private.b64")"
fi

SIGNATURE=""
if [[ -n "$PRIV_B64" ]]; then
    SIGNATURE="$(swift - "$PRIV_B64" "$SHA256" "$VERSION" "$BUILD" "$TAG" "$MIN_MACOS" <<'SWIFT'
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard let keyData = Data(base64Encoded: args[1]),
      let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
else {
    fputs("Invalid Ed25519 private key.\n", stderr)
    exit(1)
}
let payload = "\(args[2].lowercased())\n\(args[3])\n\(args[4])\n\(args[5])\n\(args[6])"
let sig = try key.signature(for: Data(payload.utf8))
print(sig.base64EncodedString())
SWIFT
)"
    echo "Signed release manifest with Ed25519."
else
    echo "Warning: no Ed25519 private key provided; manifest will be unsigned (in-place auto-install disabled)." >&2
fi

python3 - "$OUT_DIR/update-manifest.json" "$VERSION" "$BUILD" "$TAG" "$CHANNEL" "$MIN_MACOS" "$ASSET_NAME" "$SHA256" "$SIGNATURE" "$NOTES" "$PUBLISHED_AT" <<'PY'
import json, sys
out, version, build, tag, channel, min_os, asset, sha, sig, notes, pub = sys.argv[1:]
manifest = {
    "version": version,
    "build": int(build),
    "tag": tag,
    "channel": channel,
    "min_macos": min_os,
    "asset_name": asset,
    "sha256": sha,
    "signature": sig,
    "notes": notes,
    "published_at": pub,
}
with open(out, "w", encoding="utf-8") as fp:
    json.dump(manifest, fp, indent=2, ensure_ascii=False)
    fp.write("\n")
PY

echo "Created:"
echo "  $ARCHIVE_PATH"
echo "  $DMG_PATH"
echo "  $OUT_DIR/update-manifest.json"
